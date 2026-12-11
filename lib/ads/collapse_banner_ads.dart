import 'dart:async';

import 'package:amazic_ads_flutter/amazic_ads_flutter.dart';
import 'package:amazic_ads_flutter/shimmer/shimmer_banner_ads.dart';
import 'package:amazic_ads_flutter/ump/consent_manager.dart';
import 'package:amazic_ads_flutter/utils/adjust_util.dart';
import 'package:amazic_ads_flutter/utils/event_log.dart';
import 'package:amazic_ads_flutter/ads/ad_refresh_guard.dart';
import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:visibility_detector/visibility_detector.dart';

class CollapseBannerAds extends StatefulWidget {
  final String idAds;
  final CollapseBannerType type;
  final bool config;
  final Function()? onAdLoaded;
  final Function()? onAdFailedToLoad;
  final Function()? onAdImpression;
  final Function()? onAdClicked;
  final Function()? onAdDisable;
  final int refreshSec;

  /// dùng trong việc log event của tên quảng cáo vd: banner_all
  final String name;

  const CollapseBannerAds({
    super.key,
    required this.idAds,
    required this.type,
    required this.config,
    required this.refreshSec,
    this.onAdLoaded,
    this.onAdFailedToLoad,
    this.onAdImpression,
    this.onAdClicked,
    this.onAdDisable,
    required this.name,
  });

  @override
  State<CollapseBannerAds> createState() => CollapseBannerAdsState();
}

class CollapseBannerAdsState extends State<CollapseBannerAds> with WidgetsBindingObserver {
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

  ///biến kiểm tra có đang ở màn show Collapse Banner ,
  /// để khi click Continue (ở WelcomeBack có cho reload hay k)
  bool isScreenShowCollapse = true;

  void setIsOnScreenShowCollapse({required bool isOnScreenShowCollapse}) {
    isScreenShowCollapse = isOnScreenShowCollapse;
  }

  void setIsCanRefreshAd({required bool isCan}) {
    isCanRefreshAd = isCan;
    if (isCan &&
        isScreenShowCollapse &&
        mounted &&
        isAdRouteActive(context) &&
        !_backoff.isCoolingDown) {
      loadCollapseAdsQuietly();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((timeStamp) {
      loadCollapseAds();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _bannerAd?.dispose();
    stopRefreshTime();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.paused) {
      print('admob_ads --- collapse_banner: AppLifecycleState.paused');
      stopRefreshTime();
    } else if (state == AppLifecycleState.resumed) {
      print('admob_ads --- collapse_banner: AppLifecycleState.resumed');
      if (_hasLoadResult) startRefreshTime();
    }
  }

  Future<void> closeCollapse() async {
    final ad = _bannerAd;
    if (mounted) {
      setState(() {
        _bannerAd = null;
      });
    } else {
      _bannerAd = null;
    }
    ad?.dispose();
  }

  Future<void> reloadCollapse() async {
    stopRefreshTime();
    _backoff.reset();
    loadCollapseAdsQuietly();
  }

  void _onVisibilityChanged(VisibilityInfo info) {
    // VisibilityDetector có thể gọi về sau khi widget đã bị huỷ
    if (!mounted) return;
    final isVisible = info.visibleFraction > 0;
    if (isVisible == _isVisible) return;
    _isVisible = isVisible;
    if (isVisible) {
      print('admob_ads --- collapse_banner: ${widget.name} SHOW');
      if (_hasLoadResult) startRefreshTime();
    } else {
      print('admob_ads --- collapse_banner: ${widget.name} HIDDEN');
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

  Future<bool> canShowAds() async {
    return widget.config &&
        ConsentManager.instance.canRequestAds &&
        Admob.instance.isShowAllAds &&
        (await Admob.instance.isNetworkActive()) == true;
  }

  loadCollapseAds() async {
    if (!mounted) return;
    final size = await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(
      MediaQuery.sizeOf(context).width.truncate(),
    );
    print('admob_ads --- collapse_banner: size = $size');
    if (!mounted) return;
    if (size == null) {
      EventLog.logEvent('${widget.name}_fail_size_null');
      _hasLoadResult = true;
      setState(() {
        _shouldHide = true;
      });
      widget.onAdDisable?.call();
      return;
    }

    bool? isNetwork = await Admob.instance.isNetworkActive();
    if (!await canShowAds()) {
      print('admob_ads --- collapse_banner: hide collapse');
      EventLog.logEvent(
        '${widget.name}_not_request',
        parameters: {
          'config': widget.config,
          'ump': ConsentManager.instance.canRequestAds,
          'isShowAllAds': Admob.instance.isShowAllAds,
          'isNetwork': '${isNetwork == true}',
        },
      );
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

    final adRequest = _buildRequest();
    print('admob_ads --- collapse_banner: start request');
    EventLog.logEvent('${widget.name}_request');
    BannerAd(
      size: size,
      adUnitId: widget.idAds,
      listener: BannerAdListener(
        onAdLoaded: (ad) {
          if (!mounted) {
            ad.dispose();
            return;
          }
          _backoff.reset();
          _hasLoadResult = true;
          if (isScreenShowCollapse) {
            print('admob_ads --- collapse_banner: onAdLoaded');
            _replaceAd(ad as BannerAd);
          } else {
            print(
              'admob_ads --- collapse_banner: NOT onAdLoaded isScreenShowCollapse = $isScreenShowCollapse',
            );
            ad.dispose();
            setState(() {
              _isLoading = false;
              _shouldHide = _bannerAd == null;
            });
          }
          widget.onAdLoaded?.call();
        },
        onAdFailedToLoad: (ad, error) {
          print('admob_ads --- collapse_banner: onAdFailedToLoad');
          EventLog.logEvent('${widget.name}_fail', parameters: {'error': error.message});
          ad.dispose();
          if (!mounted) return;
          _backoff.onFailure();
          _hasLoadResult = true;
          setState(() {
            // còn ad cũ thì giữ lại hiển thị, không có thì ẩn
            _isLoading = false;
            _shouldHide = _bannerAd == null;
          });
          startRefreshTime();
          widget.onAdFailedToLoad?.call();
        },
        onAdImpression: (ad) {
          print('admob_ads --- collapse_banner: onAdImpression');
          startRefreshTime();
          widget.onAdImpression?.call();
          EventLog.logEvent('${widget.name}_view');
        },
        onAdClicked: (ad) {
          print('admob_ads --- collapse_banner: onAdClicked');
          widget.onAdClicked?.call();
          EventLog.logEvent('${widget.name}_click');
        },
        onAdClosed: (ad) {
          print('admob_ads --- collapse_banner: onAdClosed');
        },
        onAdOpened: (ad) {
          print('admob_ads --- collapse_banner: onAdOpened');
        },
        onAdWillDismissScreen: (ad) {
          print('admob_ads --- collapse_banner: onAdWillDismissScreen');
        },
        onPaidEvent: (ad, valueMicros, precision, currencyCode) {
          print('admob_ads --- collapse_banner: onPaidEvent');
          _trackPaid(ad, valueMicros, currencyCode);
        },
      ),
      request: adRequest,
    ).load();
  }

  AdRequest _buildRequest() {
    if (widget.type == CollapseBannerType.collapsible_bottom) {
      return AdRequest(extras: {"collapsible": "bottom"});
    } else if (widget.type == CollapseBannerType.collapsible_top) {
      return AdRequest(extras: {"collapsible": "top"});
    }
    return AdRequest();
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

  /// reload ngầm: giữ banner cũ cho tới khi có banner mới, lỗi thì giữ nguyên banner cũ
  loadCollapseAdsQuietly() async {
    // chưa có ad nào đang hiển thị -> load bình thường
    if (_bannerAd == null) {
      if (!_isLoading) loadCollapseAds();
      return;
    }
    if (_isLoadingQuietly || !mounted) return;
    _isLoadingQuietly = true;

    final size = await AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(
      MediaQuery.sizeOf(context).width.truncate(),
    );
    if (!mounted || size == null || !await canShowAds()) {
      print('admob_ads --- collapse_banner: Quietly - skip reload, keep current banner');
      _isLoadingQuietly = false;
      return;
    }

    print('admob_ads --- collapse_banner: Quietly - start request');
    EventLog.logEvent('${widget.name}_request');
    BannerAd(
      size: size,
      adUnitId: widget.idAds,
      listener: BannerAdListener(
        onAdLoaded: (ad) {
          _isLoadingQuietly = false;
          if (mounted) _backoff.reset();
          if (!mounted || !isScreenShowCollapse) {
            print(
              'admob_ads --- collapse_banner: Quietly - NOT onAdLoaded isScreenShowCollapse = $isScreenShowCollapse',
            );
            ad.dispose();
            return;
          }
          print('admob_ads --- collapse_banner: Quietly - onAdLoaded');
          _replaceAd(ad as BannerAd);
          widget.onAdLoaded?.call();
        },
        onAdFailedToLoad: (ad, error) {
          print('admob_ads --- collapse_banner: Quietly - onAdFailedToLoad, keep current banner');
          _isLoadingQuietly = false;
          EventLog.logEvent('${widget.name}_fail', parameters: {'error': error.message});
          ad.dispose();
          if (!mounted) return;
          _backoff.onFailure();
          startRefreshTime();
        },
        onAdImpression: (ad) {
          print('admob_ads --- collapse_banner: Quietly - onAdImpression');
          startRefreshTime();
          widget.onAdImpression?.call();
          EventLog.logEvent('${widget.name}_view');
        },
        onAdClicked: (ad) {
          print('admob_ads --- collapse_banner: Quietly - onAdClicked');
          widget.onAdClicked?.call();
          EventLog.logEvent('${widget.name}_click');
        },
        onPaidEvent: (ad, valueMicros, precision, currencyCode) {
          print('admob_ads --- collapse_banner: Quietly - onPaidEvent');
          _trackPaid(ad, valueMicros, currencyCode);
        },
      ),
      request: _buildRequest(),
    ).load();
  }

  ///reload native width interval time
  void startRefreshTime() {
    if (widget.refreshSec == 0 || !mounted) {
      return;
    }

    stopRefreshTime();
    print('admob_ads --- collapse_banner: startRefreshTime');
    _timerRefresh = Timer.periodic(Duration(seconds: widget.refreshSec), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      // chỉ request khi quảng cáo đang thực sự hiển thị và không trong thời gian nghỉ
      if (!_isVisible || !isAdRouteActive(context) || _backoff.isCoolingDown) return;
      if (isCanRefreshAd && isScreenShowCollapse) {
        print('admob_ads --- collapse_banner: RefreshSec - ${widget.refreshSec} Done');
        loadCollapseAdsQuietly();
      } else {
        print(
          'admob_ads --- collapse_banner: Can not refresh ad isCanRefreshAd = $isCanRefreshAd , isScreenShowCollapse = $isScreenShowCollapse',
        );
      }
    });
  }

  void stopRefreshTime() {
    _timerRefresh?.cancel();
    _timerRefresh = null;
  }
}
