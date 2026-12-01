// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:web/web.dart' as web;

import '../platform_interface/platform_interface.dart';

/// Web implementation backed by the IMA HTML5 SDK (`ima3.js`, loaded by the
/// host page). The ad renders in IMA's own `<video>` inside the container div.
final class WebInteractiveMediaAds extends InteractiveMediaAdsPlatform {
  /// Registers this class as the default instance of [InteractiveMediaAdsPlatform].
  static void registerWith(Registrar registrar) {
    InteractiveMediaAdsPlatform.instance = WebInteractiveMediaAds();
  }

  @override
  PlatformAdsLoader createPlatformAdsLoader(
    PlatformAdsLoaderCreationParams params,
  ) => _WebAdsLoader(params);

  @override
  PlatformAdsManagerDelegate createPlatformAdsManagerDelegate(
    PlatformAdsManagerDelegateCreationParams params,
  ) => _WebAdsManagerDelegate(params);

  @override
  PlatformAdDisplayContainer createPlatformAdDisplayContainer(
    PlatformAdDisplayContainerCreationParams params,
  ) => _WebAdDisplayContainer(params);

  @override
  PlatformContentProgressProvider createPlatformContentProgressProvider(
    PlatformContentProgressProviderCreationParams params,
  ) => _WebContentProgressProvider(params);

  @override
  PlatformAdsRenderingSettings createPlatformAdsRenderingSettings(
    PlatformAdsRenderingSettingsCreationParams params,
  ) => _WebAdsRenderingSettings(params);

  @override
  PlatformCompanionAdSlot createPlatformCompanionAdSlot(
    PlatformCompanionAdSlotCreationParams params,
  ) => _WebCompanionAdSlot(params);

  @override
  PlatformImaSettings createPlatformImaSettings(
    PlatformImaSettingsCreationParams params,
  ) => _WebImaSettings(params);
}

final class _WebAdDisplayContainer extends PlatformAdDisplayContainer {
  _WebAdDisplayContainer(super.params) : super.implementation() {
    ui_web.platformViewRegistry.registerViewFactory(
      _viewType,
      (int _) => element,
    );
  }

  static int _nextId = 0;

  final String _viewType = 'ima_web_container_${_nextId++}';
  final web.HTMLDivElement element = web.HTMLDivElement()
    ..style.width = '100%'
    ..style.height = '100%'
    ..style.position = 'relative'
    ..style.backgroundColor = 'black';

  _ImaAdDisplayContainer? _ima;
  _WebAdsManager? _manager;
  web.ResizeObserver? _resizeObserver;

  _ImaAdDisplayContainer get ima => _ima ??= _ImaAdDisplayContainer(element);

  void attach(_WebAdsManager manager) {
    _manager = manager;
    _resizeObserver ??= web.ResizeObserver(
      ((JSArray<web.ResizeObserverEntry> _, web.ResizeObserver _) {
        _manager?.resize(width, height);
      }).toJS,
    )..observe(element);
  }

  void detach(_WebAdsManager manager) {
    if (_manager == manager) {
      _manager = null;
    }
  }

  int get width => element.clientWidth > 0 ? element.clientWidth : 640;

  int get height => element.clientHeight > 0 ? element.clientHeight : 360;

  @override
  Widget build(BuildContext context) => _ConnectedElementView(
    key: params.key,
    viewType: _viewType,
    element: element,
    onConnected: () => params.onContainerAdded(this),
  );
}

/// Flutter reports a platform view as created before inserting it into the
/// DOM, and google.ima.AdDisplayContainer throws on a detached element. A view
/// laid out off-screen (a feed preloading the next ad slot) is inserted only
/// once it is painted, which can be any time later, so the wait is bounded by
/// this widget's life rather than a frame count.
class _ConnectedElementView extends StatefulWidget {
  const _ConnectedElementView({
    super.key,
    required this.viewType,
    required this.element,
    required this.onConnected,
  });

  final String viewType;
  final web.HTMLElement element;
  final VoidCallback onConnected;

  @override
  State<_ConnectedElementView> createState() => _ConnectedElementViewState();
}

class _ConnectedElementViewState extends State<_ConnectedElementView> {
  int? _pendingFrame;
  bool _connected = false;

  void _checkConnected() {
    _pendingFrame = null;
    if (!mounted || _connected) {
      return;
    }
    if (widget.element.isConnected) {
      _connected = true;
      widget.onConnected();
    } else {
      _pendingFrame = web.window.requestAnimationFrame(
        ((JSNumber _) => _checkConnected()).toJS,
      );
    }
  }

  @override
  void dispose() {
    final frame = _pendingFrame;
    if (frame != null) {
      web.window.cancelAnimationFrame(frame);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView(
    viewType: widget.viewType,
    onPlatformViewCreated: (_) => _checkConnected(),
  );
}

final class _WebAdsLoader extends PlatformAdsLoader {
  _WebAdsLoader(super.params) : super.implementation() {
    if (!_imaAvailable) {
      return;
    }
    final container = params.container as _WebAdDisplayContainer;
    final loader = _ImaAdsLoader(container.ima);
    loader.addEventListener(
      _imaConst('AdsManagerLoadedEvent', 'ADS_MANAGER_LOADED'),
      ((_ImaAdsManagerLoadedEvent event) {
        final settings = _ImaAdsRenderingSettings()
          ..restoreCustomPlaybackStateOnAdBreakComplete = true;
        final manager = event.getAdsManager(_progress.jsObject, settings);
        params.onAdsLoaded(
          PlatformOnAdsLoadedData(
            manager: _WebAdsManager(manager, container),
          ),
        );
      }).toJS,
    );
    loader.addEventListener(
      _imaConst('AdErrorEvent', 'AD_ERROR'),
      ((_ImaAdErrorEvent event) {
        params.onAdsLoadError(AdsLoadErrorData(error: _toAdError(event)));
      }).toJS,
    );
    _loader = loader;
  }

  _ImaAdsLoader? _loader;
  _WebContentProgressProvider _progress = _WebContentProgressProvider(
    const PlatformContentProgressProviderCreationParams(),
  );

  @override
  Future<void> contentComplete() async => _loader?.contentComplete();

  @override
  Future<void> requestAds(PlatformAdsRequest request) async {
    final loader = _loader;
    if (loader == null) {
      params.onAdsLoadError(
        const AdsLoadErrorData(
          error: AdError(
            type: AdErrorType.loading,
            code: AdErrorCode.failedToRequestAds,
            message: 'IMA HTML5 SDK (ima3.js) is not loaded',
          ),
        ),
      );
      return;
    }
    final container = params.container as _WebAdDisplayContainer;
    // Must run before the first ad plays; on mobile browsers it unlocks playback.
    container.ima.initialize();

    final progress = request.contentProgressProvider;
    if (progress is _WebContentProgressProvider) {
      _progress = progress;
    }

    final imaRequest = _ImaAdsRequest()
      ..linearAdSlotWidth = container.width
      ..linearAdSlotHeight = container.height
      ..nonLinearAdSlotWidth = container.width
      ..nonLinearAdSlotHeight = container.height ~/ 3;
    switch (request) {
      case PlatformAdsRequestWithAdTagUrl(:final adTagUrl):
        imaRequest.adTagUrl = adTagUrl;
      case PlatformAdsRequestWithAdsResponse(:final adsResponse):
        imaRequest.adsResponse = adsResponse;
    }
    if (request.adWillAutoPlay case final autoPlay?) {
      imaRequest.setAdWillAutoPlay(autoPlay);
    }
    if (request.adWillPlayMuted case final muted?) {
      imaRequest.setAdWillPlayMuted(muted);
    }
    if (request.continuousPlayback case final continuous?) {
      imaRequest.setContinuousPlayback(continuous);
    }
    if (request.vastLoadTimeout case final timeout?) {
      imaRequest.vastLoadTimeout = timeout.inMilliseconds;
    }
    loader.requestAds(imaRequest);
  }
}

class _WebAdsManager extends PlatformAdsManager {
  _WebAdsManager(this._ima, this._container)
    : super(
        adCuePoints: _ima
            .getCuePoints()
            .toDart
            .map((s) => Duration(milliseconds: (s.toDartDouble * 1000).round()))
            .toList(),
      ) {
    _container.attach(this);
  }

  final _ImaAdsManager _ima;
  final _WebAdDisplayContainer _container;
  _WebAdsManagerDelegate? _delegate;
  bool _buffering = false;

  @override
  Future<void> init({PlatformAdsRenderingSettings? settings}) async {
    if (settings is _WebAdsRenderingSettings) {
      _ima.updateAdsRenderingSettings(settings.toIma());
    }
    _ima.init(
      _container.width,
      _container.height,
      _imaConst('ViewMode', 'NORMAL'),
    );
  }

  @override
  Future<void> start(AdsManagerStartParams params) async => _ima.start();

  @override
  Future<void> setAdsManagerDelegate(
    PlatformAdsManagerDelegate delegate,
  ) async {
    if (_delegate != null) {
      return;
    }
    _delegate = delegate as _WebAdsManagerDelegate;
    for (final type in _eventTypeConstants.keys) {
      final value = _imaConstOrNull('AdEvent', _eventTypeConstants[type]!);
      if (value != null) {
        _ima.addEventListener(
          value,
          ((_ImaAdEvent event) => _onEvent(type, event)).toJS,
        );
      }
    }
    _ima.addEventListener(
      _imaConst('AdErrorEvent', 'AD_ERROR'),
      ((_ImaAdErrorEvent event) {
        _delegate?.params.onAdErrorEvent?.call(
          AdErrorEvent(error: _toAdError(event)),
        );
      }).toJS,
    );
  }

  void _onEvent(AdEventType type, _ImaAdEvent event) {
    final containerParams = _container.params;
    switch (type) {
      case AdEventType.started || AdEventType.resumed:
        containerParams.onAdRenderStarted?.call();
      case AdEventType.adBuffering:
        _setBuffering(true);
      case AdEventType.adProgress:
        _setBuffering(false);
        final data = event.getAdData();
        final current = _num(data, 'currentTime');
        final duration = _num(data, 'duration');
        if (current != null && duration != null) {
          containerParams.onAdProgress?.call(
            Duration(milliseconds: (current * 1000).round()),
            Duration(milliseconds: (duration * 1000).round()),
          );
        }
      default:
        break;
    }
    _delegate?.params.onAdEvent?.call(
      PlatformAdEvent(
        type: type,
        ad: _toPlatformAd(event.getAd()),
        adData: type == AdEventType.log ? _logData(event) : const {},
      ),
    );
  }

  void _setBuffering(bool buffering) {
    if (_buffering == buffering) {
      return;
    }
    _buffering = buffering;
    _container.params.onAdBuffering?.call(buffering);
  }

  void resize(int width, int height) =>
      _ima.resize(width, height, _imaConst('ViewMode', 'NORMAL'));

  @override
  Future<void> pause() async => _ima.pause();

  @override
  Future<void> resume() async => _ima.resume();

  @override
  Future<void> skip() async => _ima.skip();

  @override
  Future<void> discardAdBreak() async => _ima.discardAdBreak();

  @override
  Future<void> destroy() async {
    _container.detach(this);
    _ima.destroy();
  }
}

final class _WebAdsManagerDelegate extends PlatformAdsManagerDelegate {
  _WebAdsManagerDelegate(super.params) : super.implementation();
}

final class _WebContentProgressProvider
    extends PlatformContentProgressProvider {
  _WebContentProgressProvider(super.params) : super.implementation();

  /// IMA polls `currentTime`/`duration` on this object for mid-roll timing.
  final JSObject jsObject = JSObject()
    ..['currentTime'] = 0.toJS
    ..['duration'] = 0.toJS;

  @override
  Future<void> setProgress({
    required Duration progress,
    required Duration duration,
  }) async {
    jsObject['currentTime'] = (progress.inMilliseconds / 1000).toJS;
    jsObject['duration'] = (duration.inMilliseconds / 1000).toJS;
  }
}

final class _WebAdsRenderingSettings extends PlatformAdsRenderingSettings {
  _WebAdsRenderingSettings(super.params) : super.implementation();

  _ImaAdsRenderingSettings toIma() {
    final settings = _ImaAdsRenderingSettings()
      ..restoreCustomPlaybackStateOnAdBreakComplete = true
      ..loadVideoTimeout = params.loadVideoTimeout.inMilliseconds;
    if (params.bitrate case final bitrate?) {
      settings.bitrate = bitrate;
    }
    if (params.enablePreloading case final preload?) {
      settings.enablePreloading = preload;
    }
    if (params.playAdsAfterTime case final after?) {
      settings.playAdsAfterTime = after.inMilliseconds / 1000;
    }
    if (params.uiElements case final elements?) {
      settings.uiElements = [
        for (final e in elements)
          switch (e) {
            AdUIElement.adAttribution => 'adAttribution',
            AdUIElement.countdown => 'countdown',
          }.toJS,
      ].toJS;
    }
    if (params.mimeTypes case final mimeTypes?) {
      // Drop types this browser's <video> cannot play (HLS outside Safari),
      // so IMA selects a progressive rendition instead of failing the ad.
      final probe = web.HTMLVideoElement();
      final playable = mimeTypes
          .where((t) => probe.canPlayType(t).isNotEmpty)
          .toList();
      if (playable.isNotEmpty) {
        settings.mimeTypes = [for (final t in playable) t.toJS].toJS;
      }
    }
    return settings;
  }
}

final class _WebCompanionAdSlot extends PlatformCompanionAdSlot {
  _WebCompanionAdSlot(super.params) : super.implementation();

  @override
  Widget buildWidget(BuildWidgetCreationParams params) =>
      const SizedBox.shrink();
}

final class _WebImaSettings extends PlatformImaSettings {
  _WebImaSettings(super.params) : super.implementation();

  @override
  Future<void> setAutoPlayAdBreaks(bool autoPlayAdBreaks) async {}

  @override
  Future<void> setDebugMode(bool enabled) async {}

  @override
  Future<void> setFeatureFlags(Map<String, String> featureFlags) async {}

  @override
  Future<void> setMaxRedirects(int maxRedirects) async {}

  @override
  Future<void> setPlayerType(String playerType) async {}

  @override
  Future<void> setPlayerVersion(String playerVersion) async {}

  @override
  Future<void> setPpid(String ppid) async {}

  @override
  Future<void> setSessionID(String sessionID) async {}
}

const Map<AdEventType, String> _eventTypeConstants = {
  AdEventType.adBreakReady: 'AD_BREAK_READY',
  AdEventType.adBuffering: 'AD_BUFFERING',
  AdEventType.adProgress: 'AD_PROGRESS',
  AdEventType.allAdsCompleted: 'ALL_ADS_COMPLETED',
  AdEventType.clicked: 'CLICK',
  AdEventType.complete: 'COMPLETE',
  AdEventType.contentPauseRequested: 'CONTENT_PAUSE_REQUESTED',
  AdEventType.contentResumeRequested: 'CONTENT_RESUME_REQUESTED',
  AdEventType.firstQuartile: 'FIRST_QUARTILE',
  AdEventType.loaded: 'LOADED',
  AdEventType.log: 'LOG',
  AdEventType.midpoint: 'MIDPOINT',
  AdEventType.paused: 'PAUSED',
  AdEventType.resumed: 'RESUMED',
  AdEventType.skippableStateChanged: 'SKIPPABLE_STATE_CHANGED',
  AdEventType.skipped: 'SKIPPED',
  AdEventType.started: 'STARTED',
  AdEventType.thirdQuartile: 'THIRD_QUARTILE',
};

bool get _imaAvailable => _imaNamespace != null;

JSObject? get _imaNamespace {
  final google = globalContext['google'] as JSObject?;
  return google?['ima'] as JSObject?;
}

String? _imaConstOrNull(String owner, String name) {
  final ownerObj = _imaNamespace?[owner] as JSObject?;
  final typeObj = (ownerObj?['Type'] ?? ownerObj) as JSObject?;
  final value = typeObj?[name];
  return value.isA<JSString>() ? (value as JSString).toDart : null;
}

String _imaConst(String owner, String name) {
  final value = _imaConstOrNull(owner, name);
  if (value == null) {
    throw StateError('google.ima.$owner.$name is not defined');
  }
  return value;
}

double? _num(JSObject? data, String key) {
  final value = data?[key];
  return value.isA<JSNumber>() ? (value as JSNumber).toDartDouble : null;
}

Map<String, String> _logData(_ImaAdEvent event) {
  final error = event.getAdData()?['adError'] as _ImaAdError?;
  return {if (error != null) 'errorMessage': error.getMessage()};
}

AdError _toAdError(_ImaAdErrorEvent event) {
  final error = event.getError();
  final type = switch (error.getType()) {
    'adLoadError' => AdErrorType.loading,
    'adPlayError' => AdErrorType.playing,
    _ => AdErrorType.unknown,
  };
  return AdError(
    type: type,
    code: _errorCodes[error.getErrorCode()] ?? AdErrorCode.unknownError,
    message: error.getMessage(),
  );
}

// IMA HTML5 SDK numeric error codes (google.ima.AdError.ErrorCode).
const Map<int, AdErrorCode> _errorCodes = {
  100: AdErrorCode.vastMalformedResponse,
  200: AdErrorCode.vastTraffickingError,
  201: AdErrorCode.vastLinearAssetMismatch,
  301: AdErrorCode.vastLoadTimeout,
  302: AdErrorCode.vastTooManyRedirects,
  303: AdErrorCode.vastNoAdsAfterWrapper,
  400: AdErrorCode.videoPlayError,
  401: AdErrorCode.vastAssetNotFound,
  402: AdErrorCode.vastMediaLoadTimeout,
  403: AdErrorCode.vastLinearAssetMismatch,
  501: AdErrorCode.vastNonlinearAssetMismatch,
  502: AdErrorCode.overlayAdLoadingFailed,
  900: AdErrorCode.unknownError,
  1005: AdErrorCode.adsRequestNetworkError,
  1009: AdErrorCode.vastEmptyResponse,
  1010: AdErrorCode.failedToRequestAds,
  1012: AdErrorCode.adsRequestNetworkError,
  1013: AdErrorCode.vastMalformedResponse,
};

PlatformAd? _toPlatformAd(_ImaAd? ad) {
  if (ad == null) {
    return null;
  }
  final pod = ad.getAdPodInfo();
  final skipOffset = ad.getSkipTimeOffset();
  final duration = ad.getDuration();
  final maxDuration = pod.getMaxDuration();
  return PlatformAd(
    adId: ad.getAdId(),
    adPodInfo: PlatformAdPodInfo(
      adPosition: pod.getAdPosition(),
      maxDuration: maxDuration < 0
          ? null
          : Duration(milliseconds: (maxDuration * 1000).round()),
      podIndex: pod.getPodIndex(),
      timeOffset: Duration(
        milliseconds: (pod.getTimeOffset() * 1000).round(),
      ),
      totalAds: pod.getTotalAds(),
      isBumper: pod.getIsBumper(),
    ),
    adSystem: ad.getAdSystem(),
    wrapperCreativeIds: _strings(ad.getWrapperCreativeIds()),
    wrapperIds: _strings(ad.getWrapperAdIds()),
    wrapperSystems: _strings(ad.getWrapperAdSystems()),
    advertiserName: ad.getAdvertiserName(),
    companionAds: const [],
    contentType: ad.getContentType(),
    creativeAdId: ad.getCreativeAdId(),
    creativeId: ad.getCreativeId(),
    dealId: ad.getDealId(),
    description: ad.getDescription(),
    duration: duration < 0
        ? null
        : Duration(milliseconds: (duration * 1000).round()),
    width: ad.getWidth(),
    height: ad.getHeight(),
    skipTimeOffset: skipOffset < 0
        ? null
        : Duration(milliseconds: (skipOffset * 1000).round()),
    surveyUrl: ad.getSurveyUrl(),
    title: ad.getTitle(),
    traffickingParameters: ad.getTraffickingParametersString(),
    uiElements: const {},
    universalAdIds: const [],
    vastMediaBitrate: ad.getVastMediaBitrate(),
    vastMediaWidth: ad.getVastMediaWidth(),
    vastMediaHeight: ad.getVastMediaHeight(),
    isLinear: ad.isLinear(),
    isSkippable: skipOffset >= 0,
  );
}

List<String> _strings(JSArray<JSString>? values) =>
    values?.toDart.map((v) => v.toDart).toList() ?? const [];

@JS('google.ima.AdDisplayContainer')
extension type _ImaAdDisplayContainer._(JSObject _) implements JSObject {
  external _ImaAdDisplayContainer(web.HTMLElement container);
  external void initialize();
  external void destroy();
}

@JS('google.ima.AdsLoader')
extension type _ImaAdsLoader._(JSObject _) implements JSObject {
  external _ImaAdsLoader(_ImaAdDisplayContainer container);
  external void addEventListener(String type, JSFunction listener);
  external void requestAds(_ImaAdsRequest request);
  external void contentComplete();
}

@JS('google.ima.AdsRequest')
extension type _ImaAdsRequest._(JSObject _) implements JSObject {
  external _ImaAdsRequest();
  external set adTagUrl(String value);
  external set adsResponse(String value);
  external set linearAdSlotWidth(int value);
  external set linearAdSlotHeight(int value);
  external set nonLinearAdSlotWidth(int value);
  external set nonLinearAdSlotHeight(int value);
  external set vastLoadTimeout(int value);
  external void setAdWillAutoPlay(bool value);
  external void setAdWillPlayMuted(bool value);
  external void setContinuousPlayback(bool value);
}

@JS('google.ima.AdsRenderingSettings')
extension type _ImaAdsRenderingSettings._(JSObject _) implements JSObject {
  external _ImaAdsRenderingSettings();
  external set restoreCustomPlaybackStateOnAdBreakComplete(bool value);
  external set loadVideoTimeout(int value);
  external set bitrate(int value);
  external set enablePreloading(bool value);
  external set playAdsAfterTime(double value);
  external set uiElements(JSArray<JSString> value);
  external set mimeTypes(JSArray<JSString> value);
}

extension type _ImaAdsManagerLoadedEvent._(JSObject _) implements JSObject {
  external _ImaAdsManager getAdsManager(
    JSObject contentPlayback,
    _ImaAdsRenderingSettings settings,
  );
}

extension type _ImaAdsManager._(JSObject _) implements JSObject {
  external void addEventListener(String type, JSFunction listener);
  external JSArray<JSNumber> getCuePoints();
  external void init(int width, int height, String viewMode);
  external void updateAdsRenderingSettings(_ImaAdsRenderingSettings settings);
  external void start();
  external void pause();
  external void resume();
  external void skip();
  external void discardAdBreak();
  external void resize(int width, int height, String viewMode);
  external void destroy();
}

extension type _ImaAdEvent._(JSObject _) implements JSObject {
  external _ImaAd? getAd();
  external JSObject? getAdData();
}

extension type _ImaAdErrorEvent._(JSObject _) implements JSObject {
  external _ImaAdError getError();
}

extension type _ImaAdError._(JSObject _) implements JSObject {
  external int getErrorCode();
  external String getMessage();
  external String getType();
}

extension type _ImaAd._(JSObject _) implements JSObject {
  external String getAdId();
  external _ImaAdPodInfo getAdPodInfo();
  external String getAdSystem();
  external String getAdvertiserName();
  external String? getContentType();
  external String getCreativeAdId();
  external String getCreativeId();
  external String getDealId();
  external String? getDescription();
  external double getDuration();
  external int getWidth();
  external int getHeight();
  external double getSkipTimeOffset();
  external String? getSurveyUrl();
  external String? getTitle();
  external String getTraffickingParametersString();
  external int getVastMediaBitrate();
  external int getVastMediaWidth();
  external int getVastMediaHeight();
  external bool isLinear();
  external JSArray<JSString>? getWrapperAdIds();
  external JSArray<JSString>? getWrapperAdSystems();
  external JSArray<JSString>? getWrapperCreativeIds();
}

extension type _ImaAdPodInfo._(JSObject _) implements JSObject {
  external int getAdPosition();
  external double getMaxDuration();
  external int getPodIndex();
  external double getTimeOffset();
  external int getTotalAds();
  external bool getIsBumper();
}
