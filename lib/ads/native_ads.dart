import 'dart:async';

import 'package:amazic_ads_flutter/admob.dart';
import 'package:amazic_ads_flutter/shimmer/shimmer_native_ads.dart';
import 'package:amazic_ads_flutter/ump/consent_manager.dart';
import 'package:amazic_ads_flutter/utils/event_log.dart';
import 'package:amazic_ads_flutter/utils/utils.dart';
import 'package:amazic_ads_flutter/ads/ad_refresh_guard.dart';
import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../utils/adjust_util.dart';

class NativeAds extends StatefulWidget {
  final String idAds;
  final bool config;
  final double height;
  final String factoryId;
  final Widget? shimmer;
  final Function()? onAdLoaded;
  final Function()? onAdFailedToLoad;
  final Function()? onAdImpression;
  final Function()? onAdClicked;
  final int refreshSec;

  /// dùng trong việc log event của tên quảng cáo vd: banner_all
  final String name;

  const NativeAds({
    super.key,
    required this.idAds,
    required this.config,
    required this.height,
    required this.factoryId,
    required this.refreshSec,
    this.shimmer,
    this.onAdLoaded,
    this.onAdFailedToLoad,
    this.onAdImpression,
    this.onAdClicked,
    required this.name,
  });

  @override
  State<NativeAds> createState() => _NativeAdsState();
}

class _NativeAdsState extends State<NativeAds> with WidgetsBindingObserver {
  NativeAd? _nativeAd;
  bool _isLoading = false;
  bool _shouldHide = false;

  Timer? _timerRefresh;
  final AdFailureBackoff _backoff = AdFailureBackoff();
  final Key _visibilityKey = UniqueKey();
  bool _isVisible = false;

  /// đã có kết quả của lần load đầu hay chưa
  bool _hasLoadResult = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
      loadAds();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nativeAd?.dispose();
    stopRefreshTime();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.paused) {
      print('admob_ads --- native_ads: ${widget.name} AppLifecycleState.paused');
      stopRefreshTime();
    } else if (state == AppLifecycleState.resumed) {
      print('admob_ads --- native_ads: ${widget.name} AppLifecycleState.resumed');
      if (_hasLoadResult) startRefreshTime();
    }
  }

  void _onVisibilityChanged(VisibilityInfo info) {
    // VisibilityDetector có thể gọi về sau khi widget đã bị huỷ
    if (!mounted) return;
    final isVisible = info.visibleFraction > 0;
    if (isVisible == _isVisible) return;
    _isVisible = isVisible;
    if (isVisible) {
      print('admob_ads --- native_ads: ${widget.name} SHOW');
      if (_hasLoadResult) startRefreshTime();
    } else {
      print('admob_ads --- native_ads: ${widget.name} HIDDEN');
      stopRefreshTime();
    }
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: _visibilityKey,
      onVisibilityChanged: _onVisibilityChanged,
      child: _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    if (_shouldHide) {
      return adEmptyPlaceholder(canReload: widget.config && widget.refreshSec != 0);
    }

    if (_isLoading) {
      return widget.shimmer ?? ShimmerNativeAds(height: widget.height);
    }

    if (_nativeAd != null) {
      return SizedBox(
        width: MediaQuery.of(context).size.width,
        height: widget.height,
        child: AdWidget(key: ValueKey('${widget.name}_${_nativeAd.hashCode}'), ad: _nativeAd!),
      );
    }

    return adEmptyPlaceholder(canReload: widget.config && widget.refreshSec != 0);
  }

  Future<bool> canShowAds() async {
    return widget.config &&
        ConsentManager.instance.canRequestAds &&
        Admob.instance.isShowAllAds &&
        (await Admob.instance.isNetworkActive()) == true;
  }

  loadAds() async {
    bool? isNetwork = await Admob.instance.isNetworkActive();
    if (!await canShowAds()) {
      print('admob_ads --- native_ads: ${widget.name} hide native');
      EventLog.logEvent(
        '${widget.name}_not_request',
        parameters: {
          'config': '${widget.config}',
          'ump': '${ConsentManager.instance.canRequestAds}',
          'isShowAllAds': '${Admob.instance.isShowAllAds}',
          'isNetwork': '${isNetwork == true}',
        },
      );
      if (mounted) {
        _hasLoadResult = true;
        setState(() {
          _shouldHide = true;
        });
      }
      return;
    }

    if (!mounted) return;
    setState(() {
      _isLoading = true;
      _shouldHide = false;
    });
    _nativeAd?.dispose();
    print('admob_ads --- native_ads: ${widget.name} start request');
    EventLog.logEvent('${widget.name}_request');
    EventLog.logEvent('${widget.name}_request_first');
    _nativeAd = NativeAd(
      adUnitId: widget.idAds,
      factoryId: widget.factoryId,
      listener: NativeAdListener(
        onAdLoaded: (ad) {
          print('admob_ads --- native_ads: ${widget.name} onAdLoaded');
          EventLog.logEvent('${widget.name}_load');

          logNativeMediation(ad: ad, nameAds: widget.name);

          if (!mounted) {
            ad.dispose();
            return;
          }
          _backoff.reset();
          _hasLoadResult = true;
          setState(() {
            _isLoading = false;
          });
          widget.onAdLoaded?.call();
        },
        onAdFailedToLoad: (ad, error) {
          print('admob_ads --- native_ads: ${widget.name} onAdFailedToLoad');
          EventLog.logEvent('${widget.name}_fail', parameters: {'error': error.message});
          if (!mounted) {
            ad.dispose();
            return;
          }
          _backoff.onFailure();
          _hasLoadResult = true;
          setState(() {
            _nativeAd = null;
            _isLoading = false;
            _shouldHide = true;
          });
          print('admob_ads --- native_ads: ${widget.name} onAdFailedToLoad - startRefreshTime');
          startRefreshTime();
          widget.onAdFailedToLoad?.call();
        },
        onAdOpened: (ad) {
          print('admob_ads --- native_ads: ${widget.name} onAdOpened');
        },
        onAdWillDismissScreen: (ad) {
          print('admob_ads --- native_ads: ${widget.name} onAdWillDismissScreen');
        },
        onAdClosed: (ad) {
          print('admob_ads --- native_ads: ${widget.name} onAdClosed');
        },
        onAdImpression: (ad) {
          print('admob_ads --- native_ads: ${widget.name} onAdImpression');
          startRefreshTime();
          widget.onAdImpression?.call();
          EventLog.logEvent('${widget.name}_impression');
        },
        onPaidEvent: (ad, valueMicros, precision, currencyCode) {
          print(
            'admob_ads --- native_ads: ${widget.name} onPaidEvent - valueMicros= $valueMicros - currencyCode= $currencyCode',
          );
          AdjustUtil.instance.trackRevenue(
            network: ad.responseInfo?.loadedAdapterResponseInfo?.adSourceName,
            revenue: valueMicros,
            currency: currencyCode,
            adUnitId: widget.idAds,
            adFormat: widget.name,
          );
        },
        onAdClicked: (ad) {
          print('admob_ads --- native_ads: ${widget.name} onAdClicked');
          widget.onAdClicked?.call();
          EventLog.logEvent('${widget.name}_click');
        },
      ),
      request: const AdRequest(),
    )..load();
  }

  ///reload native with interval time
  void startRefreshTime() {
    if (widget.refreshSec == 0 || !mounted) {
      return;
    }
    stopRefreshTime();
    print('admob_ads --- native_ads: ${widget.name} startRefreshTime');
    _timerRefresh = Timer.periodic(Duration(seconds: widget.refreshSec), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      // chỉ request khi quảng cáo đang thực sự hiển thị và không trong thời gian nghỉ
      if (!_isVisible || !isAdRouteActive(context) || _backoff.isCoolingDown) return;
      print('admob_ads --- native_ads: ${widget.name} RefreshSec - ${widget.refreshSec} Done');
      loadAdsQuietly();
    });
  }

  void stopRefreshTime() {
    print('admob_ads --- native_ads: ${widget.name} stopRefreshTime');
    _timerRefresh?.cancel();
    _timerRefresh = null;
  }

  ///load ads before show
  loadAdsQuietly() async {
    bool? isNetwork = await Admob.instance.isNetworkActive();
    if (!await canShowAds()) {
      print('admob_ads --- native_ads: ${widget.name} Quietly - hide native');
      EventLog.logEvent(
        '${widget.name}_not_request',
        parameters: {
          'config': widget.config,
          'ump': ConsentManager.instance.canRequestAds,
          'isShowAllAds': Admob.instance.isShowAllAds,
          'isNetwork': '${isNetwork == true}',
        },
      );
      return;
    }
    if (!mounted) return;
    late NativeAd tempAd;

    EventLog.logEvent('${widget.name}_request');
    tempAd = NativeAd(
      adUnitId: widget.idAds,
      factoryId: widget.factoryId,
      listener: NativeAdListener(
        onAdLoaded: (ad) {
          final oldAd = _nativeAd;
          final newAd = ad as NativeAd;

          EventLog.logEvent('${widget.name}_load');

          logNativeMediation(ad: ad, nameAds: '${widget.name} Quietly');

          if (!mounted) {
            newAd.dispose();
            return;
          }
          _backoff.reset();

          setState(() {
            _nativeAd = newAd;
            _isLoading = false;
            _shouldHide = false;
          });

          // chỉ huỷ ad cũ sau khi frame mới (với ad mới) đã render xong
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (oldAd != null && !identical(oldAd, newAd)) oldAd.dispose();
          });
          print('admob_ads --- native_ads: ${widget.name} Quietly - onAdLoaded $newAd');
        },
        onAdFailedToLoad: (ad, error) {
          print('admob_ads --- native_ads: ${widget.name} Quietly - onAdFailedToLoad');
          EventLog.logEvent('${widget.name}_fail', parameters: {'error': error.message});
          ad.dispose();
          if (!mounted) return;
          _backoff.onFailure();
          startRefreshTime();
        },
        onPaidEvent: (ad, valueMicros, precision, currencyCode) {
          print('admob_ads --- native_ads: ${widget.name} Quietly - onPaidEvent');
          AdjustUtil.instance.trackRevenue(
            network: ad.responseInfo?.loadedAdapterResponseInfo?.adSourceName,
            revenue: valueMicros,
            currency: currencyCode,
            adUnitId: widget.idAds,
            adFormat: widget.name,
          );
        },
        onAdImpression: (ad) {
          print('admob_ads --- native_ads: ${widget.name} Quietly - onAdImpression');
          EventLog.logEvent('${widget.name}_impression');
        },
        onAdClicked: (ad) {
          print('admob_ads --- native_ads: ${widget.name} Quietly - onAdClicked');
          EventLog.logEvent('${widget.name}_click');
        },
      ),
      request: const AdRequest(),
    );
    tempAd.load();
  }
}
