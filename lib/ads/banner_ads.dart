import 'dart:async';

import 'package:amazic_ads_flutter/admob.dart';
import 'package:amazic_ads_flutter/shimmer/shimmer_banner_ads.dart';
import 'package:amazic_ads_flutter/ump/consent_manager.dart';
import 'package:amazic_ads_flutter/utils/event_log.dart';
import 'package:amazic_ads_flutter/ads/ad_refresh_guard.dart';
import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../utils/adjust_util.dart';

class BannerAds extends StatefulWidget {
  final String idAds;
  final Function()? onAdLoaded;
  final Function()? onAdFailedToLoad;
  final Function()? onAdImpression;
  final Function()? onAdClicked;
  final Function()? onAdDisable;
  final bool config;

  /// dùng trong việc log event của tên quảng cáo vd: banner_all
  final String name;
  final int refreshSec;

  const BannerAds({
    super.key,
    required this.idAds,
    this.onAdLoaded,
    this.onAdFailedToLoad,
    this.onAdImpression,
    this.onAdClicked,
    this.onAdDisable,
    required this.config,
    required this.name,
    required this.refreshSec,
  });

  @override
  State<BannerAds> createState() => _BannerAdsState();
}

class _BannerAdsState extends State<BannerAds> with WidgetsBindingObserver {
  BannerAd? _bannerAd;
  bool _isLoading = false;
  bool _shouldHide = false;
  bool _isLoadingQuietly = false;

  Timer? _timerRefresh;
  final AdFailureBackoff _backoff = AdFailureBackoff();
  final Key _visibilityKey = UniqueKey();
  bool _isVisible = false;

  /// đã có kết quả của lần load đầu hay chưa
  bool _hasLoadResult = false;
  bool isCanRefreshAd = true;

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
    stopRefreshTime();
    _bannerAd?.dispose();
    _bannerAd = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    if (state == AppLifecycleState.paused) {
      print('admob_ads --- banner_ads: AppLifecycleState.paused');
      stopRefreshTime();
    } else if (state == AppLifecycleState.resumed) {
      print('admob_ads --- banner_ads: AppLifecycleState.resumed');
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
      print('admob_ads --- banner_ads: ${widget.name} SHOW');
      if (_hasLoadResult) startRefreshTime();
    } else {
      print('admob_ads --- banner_ads: ${widget.name} HIDDEN');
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
      return ShimmerBannerAds();
    }

    if (_bannerAd != null) {
      return Container(
        key: Key('${widget.name}_${_bannerAd.hashCode}'),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: Colors.black, width: 1)),
        ),
        child: SizedBox(
          width: _bannerAd!.size.width.toDouble(),
          height: _bannerAd!.size.height.toDouble(),
          child: AdWidget(key: ValueKey('${widget.name}_${_bannerAd.hashCode}'), ad: _bannerAd!),
        ),
      );
    }
    return adEmptyPlaceholder(canReload: widget.config && widget.refreshSec != 0);
  }

  Future<bool> _canRequestAds() async {
    bool? isNetwork = await Admob.instance.isNetworkActive();
    final canRequest = widget.config &&
        ConsentManager.instance.canRequestAds &&
        Admob.instance.isShowAllAds &&
        isNetwork != false;
    if (!canRequest) {
      EventLog.logEvent(
        '${widget.name}_not_request',
        parameters: {
          'config': widget.config,
          'ump': ConsentManager.instance.canRequestAds,
          'isShowAllAds': Admob.instance.isShowAllAds,
          'isNetwork': '${isNetwork == true}',
        },
      );
    }
    return canRequest;
  }

  /// Thay ad đang hiển thị bằng [newAd], ad cũ chỉ bị huỷ sau khi frame mới render xong
  void _replaceAd(BannerAd newAd) {
    final oldAd = _bannerAd;
    setState(() {
      _bannerAd = newAd;
      _isLoading = false;
      _shouldHide = false;
    });
    if (oldAd != null && !identical(oldAd, newAd)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldAd.dispose());
    }
  }

  void _trackPaid(Ad ad, double valueMicros, String currencyCode) {
    AdjustUtil.instance.trackRevenue(
      network: ad.responseInfo?.loadedAdapterResponseInfo?.adSourceName,
      revenue: valueMicros,
      currency: currencyCode,
      adUnitId: widget.idAds,
      adFormat: widget.name,
    );
  }

  /// load lần đầu: hiển thị shimmer, lỗi thì ẩn banner
  loadAds() async {
    if (!mounted) return;
    final size = await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(
      MediaQuery.sizeOf(context).width.truncate(),
    );
    print('admob_ads --- banner_ads: size= $size');
    if (!mounted) return;
    if (size == null) {
      _hasLoadResult = true;
      setState(() {
        _shouldHide = true;
      });
      EventLog.logEvent('${widget.name}_fail_size_null');
      widget.onAdDisable?.call();
      return;
    }
    if (!await _canRequestAds()) {
      print('admob_ads --- banner_ads: hide banner');
      if (!mounted) return;
      _hasLoadResult = true;
      setState(() {
        _shouldHide = true;
      });
      widget.onAdDisable?.call();
      return;
    }
    if (!mounted) return;

    setState(() {
      _isLoading = true;
      _shouldHide = false;
    });
    print('admob_ads --- banner_ads: start request');
    EventLog.logEvent('${widget.name}_request');
    BannerAd(
      size: size,
      adUnitId: widget.idAds,
      listener: BannerAdListener(
        onAdLoaded: (ad) {
          print('admob_ads --- banner_ads: onAdLoaded');
          if (!mounted) {
            ad.dispose();
            return;
          }
          _backoff.reset();
          _hasLoadResult = true;
          _replaceAd(ad as BannerAd);
          widget.onAdLoaded?.call();
        },
        onAdFailedToLoad: (ad, error) {
          print('admob_ads --- banner_ads: onAdFailedToLoad');
          EventLog.logEvent('${widget.name}_fail', parameters: {'error': error.message});
          ad.dispose();
          if (!mounted) return;
          _backoff.onFailure();
          _hasLoadResult = true;
          if (_bannerAd != null) {
            // vẫn còn ad cũ -> giữ lại hiển thị
            setState(() {
              _isLoading = false;
              _shouldHide = false;
            });
          } else {
            setState(() {
              _isLoading = false;
              _shouldHide = true;
            });
          }
          startRefreshTime();
          widget.onAdFailedToLoad?.call();
        },
        onAdImpression: (ad) {
          print('admob_ads --- banner_ads: onAdImpression');
          startRefreshTime();
          widget.onAdImpression?.call();
          EventLog.logEvent('${widget.name}_view');
        },
        onAdClicked: (ad) {
          print('admob_ads --- banner_ads: onAdClicked');
          widget.onAdClicked?.call();
          EventLog.logEvent('${widget.name}_click');
        },
        onAdClosed: (ad) {
          print('admob_ads --- banner_ads: onAdClosed');
        },
        onAdOpened: (ad) {
          print('admob_ads --- banner_ads: onAdOpened');
        },
        onAdWillDismissScreen: (ad) {
          print('admob_ads --- banner_ads: onAdWillDismissScreen');
        },
        onPaidEvent: (ad, valueMicros, precision, currencyCode) {
          print('admob_ads --- banner_ads: onPaidEvent');
          _trackPaid(ad, valueMicros, currencyCode);
        },
      ),
      request: const AdRequest(),
    ).load();
  }

  /// reload ngầm: giữ banner cũ cho tới khi có banner mới, lỗi thì giữ nguyên banner cũ
  loadAdsQuietly() async {
    // chưa có ad nào đang hiển thị -> load bình thường
    if (_bannerAd == null) {
      if (!_isLoading) loadAds();
      return;
    }
    if (_isLoadingQuietly || !mounted) return;
    _isLoadingQuietly = true;

    final size = await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(
      MediaQuery.sizeOf(context).width.truncate(),
    );
    if (!mounted || size == null || !await _canRequestAds()) {
      print('admob_ads --- banner_ads: Quietly - skip reload, keep current banner');
      _isLoadingQuietly = false;
      return;
    }

    print('admob_ads --- banner_ads: Quietly - start request');
    EventLog.logEvent('${widget.name}_request');
    BannerAd(
      size: size,
      adUnitId: widget.idAds,
      listener: BannerAdListener(
        onAdLoaded: (ad) {
          print('admob_ads --- banner_ads: Quietly - onAdLoaded');
          _isLoadingQuietly = false;
          if (!mounted) {
            ad.dispose();
            return;
          }
          _backoff.reset();
          _replaceAd(ad as BannerAd);
          widget.onAdLoaded?.call();
        },
        onAdFailedToLoad: (ad, error) {
          print('admob_ads --- banner_ads: Quietly - onAdFailedToLoad, keep current banner');
          _isLoadingQuietly = false;
          EventLog.logEvent('${widget.name}_fail', parameters: {'error': error.message});
          ad.dispose();
          if (!mounted) return;
          _backoff.onFailure();
          startRefreshTime();
        },
        onAdImpression: (ad) {
          print('admob_ads --- banner_ads: Quietly - onAdImpression');
          widget.onAdImpression?.call();
          EventLog.logEvent('${widget.name}_view');
        },
        onAdClicked: (ad) {
          print('admob_ads --- banner_ads: Quietly - onAdClicked');
          widget.onAdClicked?.call();
          EventLog.logEvent('${widget.name}_click');
        },
        onPaidEvent: (ad, valueMicros, precision, currencyCode) {
          print('admob_ads --- banner_ads: Quietly - onPaidEvent');
          _trackPaid(ad, valueMicros, currencyCode);
        },
      ),
      request: const AdRequest(),
    ).load();
  }

  void startRefreshTime() {
    if (widget.refreshSec == 0 || !mounted) {
      return;
    }
    stopRefreshTime();
    print('admob_ads --- banner_ads: startRefreshTime');
    _timerRefresh = Timer.periodic(Duration(seconds: widget.refreshSec), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      // chỉ request khi quảng cáo đang thực sự hiển thị và không trong thời gian nghỉ
      if (!_isVisible || !isAdRouteActive(context) || _backoff.isCoolingDown) return;
      if (isCanRefreshAd) {
        print('admob_ads --- banner_ads: RefreshSec - ${widget.refreshSec} Done');
        loadAdsQuietly();
      } else {
        print('admob_ads --- banner_ads: Can not refresh ad isCanRefreshAd = $isCanRefreshAd');
      }
    });
  }

  void stopRefreshTime() {
    _timerRefresh?.cancel();
    _timerRefresh = null;
  }
}
