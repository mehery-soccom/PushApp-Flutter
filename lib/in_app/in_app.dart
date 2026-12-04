part of mehery_sender;

mixin PushappInAppMixin on PushappCoreMixin {
Future<void> _pollForNotificationData(String userId) async {
      if (!isDeviceRegistered) {
      sdkPrint(PushappBase.deviceRegistrationPendingMessage);
      return;
    }
    sdkPrint("poll calling");
    try {
      final pollUserId = userId.trim().isNotEmpty ? userId.trim() : this.userId.trim();
      if (pollUserId.isEmpty) {
        sdkPrint('Skipping in-app poll — no user id yet');
        return;
      }
      var deviceId = await Pushapp.getDeviceId();
      final deviceHeaders = await getDeviceHeaders();
      final contactId = "${pollUserId}_$deviceId";
      sdkPrint(contactId);

      final url = '$serverUrl/pushapp/api/v1/notification/in-app/poll';
      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };
      final requestBody = {
        'contact_id': contactId,
      };

      // Make HTTP request to poll endpoint
      final response = await _meSendHttpPost(
        Uri.parse(url),
        headers: requestHeaders,
        body: jsonEncode(requestBody),
        label: 'in_app_poll',
      );
      sdkPrint("Poll response body: ${response.body}");

      if (response.statusCode == 200) {
        final responseData = jsonDecode(response.body);
        sdkPrint("Poll response data: $responseData");

        if (responseData['success'] == true) {
          sdkPrint("Result Poll");
          final results = responseData['results'];

          if (results is List && results.isNotEmpty) {
            final inlineItems = <Map<String, dynamic>>[];
            final tooltipItems = <Map<String, dynamic>>[];
            final overlayItems = <Map<String, dynamic>>[];

            for (final raw in results) {
              final item = meSendCoerceMap(raw);
              if (item == null) {
                continue;
              }
              if (item['template'] == null) {
                final messageId = meSendParseString(item['messageId']);
                sdkPrint(
                  'Skipping poll item without template (tracking-only): $messageId',
                );
                if (messageId.isNotEmpty && contactId.isNotEmpty) {
                  await ackNotification(contactId, messageId);
                }
                continue;
              }
              final style = meSendCoerceMap(item['template']?['style']);
              final code = meSendParseString(style?['code']);
              if (meSendIsTooltipInAppTemplateCode(code) &&
                  item['event']?['event_data']?['compare'] != null) {
                tooltipItems.add(item);
              } else if (meSendIsInlineInAppTemplateCode(code)) {
                inlineItems.add(item);
              } else {
                overlayItems.add(item);
              }
            }

            // Inline slots render in-place and must not wait for tooltips/overlays.
            for (final item in inlineItems) {
              try {
                await _dispatchInlineInAppMessage(item);
              } catch (e) {
                sdkPrint('Error dispatching inline in-app: $e');
              }
            }

            for (final item in tooltipItems) {
              try {
                await _showTooltipFromPollResult(item, contactId);
              } catch (e) {
                sdkPrint('Error showing tooltip in-app: $e');
              }
            }

            for (final item in overlayItems) {
              _notificationQueue.add(item);
            }

            _processNextFromQueue();
          } else {
            sdkPrint("No new notifications from poll — keeping existing queue.");
          }
        } else {
          sdkPrint("Poll failed: ${responseData['message']}");
        }
      } else {
        sdkPrint("Poll request failed with status: ${response.statusCode}");
        sdkPrint("Response body: ${response.body}");
      }
    } catch (e) {
      sdkPrint("Error polling for notification data: $e");
    }
  }


  Future<void> _dispatchInlineInAppMessage(Map<String, dynamic> data) async {
    final templateStyle =
        meSendCoerceMap(data['template']?['style']) ?? <String, dynamic>{};
    final htmlContent = meSendParseHtmlContent(templateStyle['html']);
    final placeholderId = meSendParseString(
      data['event']?['event_data']?['compare'],
    );
    final messageId = meSendParseString(data['messageId']);
    final filterId = meSendParseString(data['filterId']);

    final deviceId = await Pushapp.getDeviceId();
    final contactId = '${userId}_$deviceId';
    if (messageId.isNotEmpty && contactId.isNotEmpty) {
      await ackNotification(contactId, messageId);
    }

    if (placeholderId.isEmpty || htmlContent.isEmpty) {
      sdkPrint('Inline in-app skipped — missing placeholder or html');
      return;
    }

    sdkPrint('Dispatching inline in-app to placeholder: $placeholderId');
    _notifyPlaceholder(
      placeholderId,
      [htmlContent],
      messageId,
      filterId,
      templateStyle: templateStyle,
    );
  }

  Future<void> _showTooltipFromPollResult(
    Map<String, dynamic> item,
    String contactId,
  ) async {
    final compareId = meSendParseString(
      item['event']?['event_data']?['compare'],
    );
    if (compareId.isEmpty) {
      return;
    }

    final sdk = TooltipSdk();
    sdk.processApiResponse({'results': [item]});
    await sdk.showTooltipFor(compareId);

    final messageId = meSendParseString(item['messageId']);
    if (messageId.isNotEmpty && contactId.isNotEmpty) {
      await ackNotification(contactId, messageId);
    }
  }

  /// Frees the in-app queue and shows the next overlay.
  ///
  /// [latchId] is the [_queueLatchId] captured when the calling overlay was
  /// displayed. Releases without it free whatever overlay is current, which is
  /// only safe from code running synchronously with the display decision.
  void _onNotificationClosed([int? latchId]) {
    if (!_isProcessingQueue) {
      return;
    }
    if (latchId != null && latchId != _queueLatchId) {
      // A newer overlay owns the queue; this overlay already reported closure.
      return;
    }
    _isProcessingQueue = false;
    _processNextFromQueue();
  }

  void _processNextFromQueue() {
    sdkPrint("Queue");
    sdkPrint(' queue data ${_notificationQueue.length}');

    while (_notificationQueue.isNotEmpty) {
      final peek = meSendCoerceMap(_notificationQueue.first);
      if (peek == null) {
        _notificationQueue.removeAt(0);
        continue;
      }
      final code = meSendParseString(
        meSendCoerceMap(peek['template']?['style'])?['code'],
      );
      if (meSendIsInlineInAppTemplateCode(code)) {
        _notificationQueue.removeAt(0);
        unawaited(_dispatchInlineInAppMessage(peek));
        continue;
      }
      break;
    }

    if (_isProcessingQueue || _notificationQueue.isEmpty) {
      return;
    }

    _isProcessingQueue = true;
    _queueLatchId++;

    final nextItem = _notificationQueue.removeAt(0);
    sdkPrint("Showing queued notification: $nextItem");

    _processNotificationData(nextItem);
  }

  String getAlignment(Map<String, dynamic> style) {
    sdkPrint(style.toString());
    final vertical =
        meSendParseString(style['vertical_align'], fallback: 'flex-end');
    final horizontal =
        meSendParseString(style['horizontal_align'], fallback: 'flex-end');

    String verticalPart;
    switch (vertical) {
      case 'flex-start':
        verticalPart = 'top';
        break;
      case 'center':
        verticalPart = 'center';
        break;
      case 'flex-end':
      default:
        verticalPart = 'bottom';
    }

    String horizontalPart;
    switch (horizontal) {
      case 'flex-start':
        horizontalPart = 'left';
        break;
      case 'center':
        horizontalPart = 'center';
        break;
      case 'flex-end':
      default:
        horizontalPart = 'right';
    }

    return '$verticalPart-$horizontalPart';
  }


// ✅ NEW: Method to process notification data (extracted from existing logic)
  void _processNotificationData(Map<String, dynamic> data) async{
    final templateStyle =
        meSendCoerceMap(data['template']?['style']) ?? <String, dynamic>{};
    final type = meSendParseString(templateStyle['code']);
    final htmlContent = meSendParseHtmlContent(templateStyle['html']);
    final contentList = htmlContent.isNotEmpty ? [htmlContent] : [];
    final style = templateStyle;

    sdkPrint("Processing notification data - Type: $type");

    // ✅ Get contact_id and messageId for ACK
    final messageId = meSendParseString(data['messageId']);
    final filterId = meSendParseString(data['filterId']);
    var deviceId = await Pushapp.getDeviceId();
    final contactId = "${userId}_$deviceId";

    // 🔔 Immediately send ACK for the notification
    if (messageId.isNotEmpty && contactId.isNotEmpty) {
      await ackNotification(contactId, messageId);
    }

    final overlayContext = _resolveInAppContext();
    if (overlayContext == null &&
        type.isNotEmpty &&
        !type.toLowerCase().contains('inline')) {
      sdkPrint('In-app overlay skipped — no mounted navigator context');
      _onNotificationClosed();
      return;
    }

    if (type.toLowerCase().contains('popup') ||
        type.toLowerCase().contains('roadblock') ||
        type.toLowerCase().contains('roadblock-image')) {
      sdkPrint("POPUP or ROADBLOCK");
      if (contentList.isNotEmpty && overlayContext != null) {
        _showPopupRoadblock(
          contentList,
          messageId,
          filterId,
          overlayContext,
          templateStyle: templateStyle,
        );
      }
    }
    if (type.toLowerCase().contains('bottomsheet')) {
      sdkPrint("BottomSheet");
      if (contentList.isNotEmpty && overlayContext != null) {
        _showBottomSheetBanner(
          contentList,
          messageId,
          filterId,
          overlayContext,
          templateStyle: templateStyle,
        );
      }
    }

    if (type.toLowerCase().contains('banner')) {
      sdkPrint("BANNER");
      if (contentList.isNotEmpty && overlayContext != null) {
        sdkPrint("Going in Show Banner");
        _showBanner(
          contentList,
          messageId,
          filterId,
          overlayContext,
          templateStyle: templateStyle,
          align: "top",
        );
      }
    }
    if (type.toLowerCase().contains('pip') ||
        type.toLowerCase().contains('picture-in-picture')) {
      sdkPrint("PIP STARTED");
      sdkPrint(style.toString());
      final align = getAlignment(style);
      sdkPrint(align);
      if (contentList.isNotEmpty && overlayContext != null) {
        _showPip(
          contentList,
          messageId,
          filterId,
          overlayContext,
          align: align,
          templateStyle: templateStyle,
        );
      }
    }
    if (type.toLowerCase().contains('floater')) {
      final align = getAlignment(style);
      final draggable = meSendParseBool(templateStyle['draggable']);
      sdkPrint("Going in Show Floater");
      if (contentList.isNotEmpty && overlayContext != null) {
        sdkPrint("Calling Show Floater");
        _showFloater(
          contentList,
          overlayContext,
          align: align,
          draggable: draggable,
        );
      }
    }

    if (type.toLowerCase().contains('inline')) {
      final placeholderId = meSendParseString(
        data['event']?['event_data']?['compare'],
      );
      sdkPrint("PlaceholderId $placeholderId");
      sdkPrint("contentList $contentList");
      if (placeholderId.isNotEmpty && contentList.isNotEmpty) {
        sdkPrint("Dispatching content to placeholder: $placeholderId");
        _notifyPlaceholder(
          placeholderId,
          contentList,
          messageId,
          filterId,
          templateStyle: templateStyle,
        );
      } else {
        sdkPrint("Placeholder data invalid or content missing.");
      }
      _onNotificationClosed();
      return;
    }

    if (type.isEmpty) {
      sdkPrint('In-app item has no template type — queue advanced');
      _onNotificationClosed();
    }
  }



  void _notifyPlaceholder(
    String placeholderId,
    List<dynamic> contentList,
    String? messageId,
    String? filterId, {
    Map<String, dynamic>? templateStyle,
  }) {
    if (templateStyle != null) {
      _placeholderTemplateStyles[placeholderId] = templateStyle;
    }
    final listener = _placeholderListeners[placeholderId];
    if (listener != null) {
      listener(contentList, messageId!, filterId!);
    } else {
      sdkPrint("No listener registered for placeholder: $placeholderId");
    }
  }




  void _showPip(
      List<dynamic> contentList,
      String messageId,
      String filterId,
      BuildContext context, {
        String align = "bottom-right", // supports 9 alignments
        Map<String, dynamic>? templateStyle,
      }) {
    if (contentList.isEmpty || contentList.first is! String) return;

    final htmlContent = contentList.first as String;
    final pipImageUrl = _firstCreativeImageUrl(htmlContent, templateStyle);
    final pipVideoUrl = meSendParseString(templateStyle?['video_url']).trim();
    final useNativeImage =
        pipImageUrl.startsWith('http') && pipVideoUrl.isEmpty;

    // --- START WebViewController INITIALIZATION (FIXED FOR iOS VIDEO) ---
    PlatformWebViewControllerCreationParams params;
    if (Platform.isIOS) {
      // 1. Define the WebKit parameters
      params = WebKitWebViewControllerCreationParams(
        // CRITICAL FIX 1: Set allowsInlineMediaPlayback to true
        allowsInlineMediaPlayback: true,
        // CRITICAL FIX 2: Allows autoplay for ALL media types
        mediaTypesRequiringUserAction: {},
      );
    } else {
      // 2. Use the default configuration for other platforms
      params = const PlatformWebViewControllerCreationParams();
    }

    // 3. Create the controller using the platform parameters
    final controller = WebViewController.fromPlatformCreationParams(params);
    // --- END WebViewController INITIALIZATION ---


    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..addJavaScriptChannel(
        'InAppChannel',
        onMessageReceived: (JavaScriptMessage message) {
          _handleJsMessage(message.message, messageId, filterId);
          if (Navigator.canPop(context)) {
            Navigator.of(context).pop();
          }
          _onNotificationClosed();
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (url) async {
            await controller.runJavaScript('''
          window.handleClick = function(eventType, lab, val) {
            var message = JSON.stringify({
              event: eventType,
              timestamp: Date.now(),
              data: { url: "", label: lab, value: val }
            });
            InAppChannel.postMessage(message);
          };
        ''');

            // ✅ Enhanced JS to aggressively disable controls/fullscreen
            await controller.runJavaScript('''
          document.querySelectorAll('video').forEach(function(v) {
            v.controls = false;
            v.removeAttribute('controls'); // Aggressive control removal
            v.style.pointerEvents = 'none'; // Prevents tap-to-fullscreen
            v.muted = true;
            v.playsInline = true;
            v.autoplay = true;

            var playPromise = v.play();
            if (playPromise !== undefined) {
              playPromise.catch(function(error) {
                console.log('Autoplay blocked', error);
              });
            }
          });
        ''');
          },
          onNavigationRequest: (request) {
            final url = request.url;
            if (url.startsWith('http')) {
              _handleCta(url);
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
        ),
      )
      ..loadHtmlString(htmlContent);

    // Map align string to Alignment
    final alignment = {
      'top-left': Alignment.topLeft,
      'top-center': Alignment.topCenter,
      'top-right': Alignment.topRight,
      'center-left': Alignment.centerLeft,
      'center-center': Alignment.center,
      'center-right': Alignment.centerRight,
      'bottom-left': Alignment.bottomLeft,
      'bottom-center': Alignment.bottomCenter,
      'bottom-right': Alignment.bottomRight,
    }[align] ?? Alignment.bottomRight;

    showDialog(
      context: context,
      barrierDismissible: true,
      barrierColor: Colors.transparent,
      builder: (ctx) => Material(
        type: MaterialType.transparency, // Removes white dialog background
        child: Stack(
          children: [
            Align(
              alignment: alignment,
              child: Container(
                height: 200,
                width: 120,
                margin: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: const [
                    BoxShadow(blurRadius: 8, color: Colors.black26),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: useNativeImage
                            ? Image.network(
                                pipImageUrl,
                                fit: BoxFit.cover,
                                alignment: Alignment.center,
                                errorBuilder: (context, error, stackTrace) =>
                                    WebViewWidget(controller: controller),
                              )
                            : ColoredBox(
                                color: Colors.transparent,
                                child: WebViewWidget(controller: controller),
                              ),
                      ),

                      /// Overlay Click Handler (transparent touch layer)
                      Positioned.fill(
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: () {
                              _expandPipToFullscreen(
                                pipContext: ctx,
                                overlayContext: context,
                                htmlContent: htmlContent,
                                messageId: messageId,
                                filterId: filterId,
                                templateStyle: templateStyle,
                              );
                            },
                          ),
                        ),
                      ),

                      /// Expand control on compact PiP (not the close/X).
                      Positioned(
                        top: 8,
                        right: 8,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            _expandPipToFullscreen(
                              pipContext: ctx,
                              overlayContext: context,
                              htmlContent: htmlContent,
                              messageId: messageId,
                              filterId: filterId,
                              templateStyle: templateStyle,
                            );
                          },
                          child: Container(
                            height: 32,
                            width: 32,
                            decoration: BoxDecoration(
                              color: Colors.black54,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Center(
                              child: Icon(
                                Icons.share,
                                size: 18,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Close the small PiP dialog first, then open the fullscreen overlay on the
  /// next frame. Showing the second dialog immediately on iOS can inherit the
  /// PiP's 120x200 constraints, so the expanded view stays stuck in the middle.
  void _expandPipToFullscreen({
    required BuildContext pipContext,
    required BuildContext overlayContext,
    required String htmlContent,
    required String messageId,
    required String filterId,
    Map<String, dynamic>? templateStyle,
  }) {
    Navigator.of(pipContext).pop();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!overlayContext.mounted) {
        _onNotificationClosed();
        return;
      }
      final imageUrl = _firstCreativeImageUrl(htmlContent, templateStyle);
      if (imageUrl.startsWith('http')) {
        _presentPipFullscreen(
          context: overlayContext,
          imageUrl: imageUrl,
          messageId: messageId,
          filterId: filterId,
          templateStyle: templateStyle,
        );
        return;
      }
      _showPopupRoadblock(
        [htmlContent],
        messageId,
        filterId,
        overlayContext,
        templateStyle: templateStyle,
      );
    });
  }

  String _firstCreativeImageUrl(String html, [Map<String, dynamic>? style]) {
    final fromStyle = meSendParseString(style?['image_url']).trim();
    if (fromStyle.startsWith('http')) {
      return fromStyle;
    }

    final decoded = html
        .replaceAll('&quot;', '"')
        .replaceAll('&#34;', '"')
        .replaceAll('&amp;', '&');

    final cssUrl = RegExp(
      r'''url\(["']?(https?://[^"')]+)["']?\)''',
      caseSensitive: false,
    ).firstMatch(decoded);
    if (cssUrl != null) {
      return cssUrl.group(1) ?? '';
    }

    for (final match in RegExp(
      r'''src=["']([^"']+)["']''',
      caseSensitive: false,
    ).allMatches(decoded)) {
      final src = (match.group(1) ?? '').trim();
      if (src.startsWith('http')) {
        return src;
      }
    }
    return '';
  }

  void _presentPipFullscreen({
    required BuildContext context,
    required String imageUrl,
    required String messageId,
    required String filterId,
    Map<String, dynamic>? templateStyle,
  }) {
    final notificationClickUrl = _resolveNotificationClickUrl(templateStyle);

    Navigator.of(context, rootNavigator: true).push(
      PageRouteBuilder<void>(
        opaque: true,
        fullscreenDialog: true,
        barrierDismissible: false,
        pageBuilder: (dialogContext, animation, secondaryAnimation) {
          Widget photo = Image.network(
            imageUrl,
            fit: BoxFit.cover,
            alignment: Alignment.center,
            width: double.infinity,
            height: double.infinity,
            errorBuilder: (context, error, stackTrace) =>
                const Center(child: Text("Failed to load image")),
          );
          if (notificationClickUrl.isNotEmpty) {
            photo = GestureDetector(
              onTap: () async {
                await _handleEngagementNotificationClick(
                  messageId: messageId,
                  filterId: filterId,
                  notificationUrl: notificationClickUrl,
                );
                if (dialogContext.mounted && Navigator.canPop(dialogContext)) {
                  Navigator.of(dialogContext).pop();
                }
                _onNotificationClosed();
              },
              child: photo,
            );
          }

          return MediaQuery.removePadding(
            context: dialogContext,
            removeTop: true,
            removeBottom: true,
            removeLeft: true,
            removeRight: true,
            child: Material(
              color: Colors.black,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(child: photo),
                  Positioned(
                    top: MediaQuery.paddingOf(context).top + 8,
                    right: 16,
                    child: _inAppCloseButton(
                      templateStyle: templateStyle,
                      onPressed: () {
                        trackInAppEvent(
                          messageId: messageId,
                          event: "dismissed",
                          completion: (success) {},
                        );
                        Navigator.of(dialogContext).pop();
                        _onNotificationClosed();
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showFloater(
      List<dynamic> contentList,
      BuildContext context, {
        String align = "bottom-right", // supports 9 alignments
        bool draggable = false,
      }) {
    if (contentList.isEmpty || contentList.first is! String) return;
    final String finalAlign = align;
    final htmlContent = contentList.first as String;

    // --- START WebViewController INITIALIZATION (FIXED FOR iOS VIDEO) ---
    PlatformWebViewControllerCreationParams params;
    if (Platform.isIOS) {
      // 1. Define the WebKit parameters
      params = WebKitWebViewControllerCreationParams(
        // CRITICAL FIX 1: Set allowsInlineMediaPlayback to true
        allowsInlineMediaPlayback: true,
        // CRITICAL FIX 2: Allows autoplay for ALL media types
        mediaTypesRequiringUserAction: {},
      );
    } else {
      // 2. Use the default configuration for other platforms
      params = const PlatformWebViewControllerCreationParams();
    }

    // 3. Create the controller using the platform parameters
    final controller = WebViewController.fromPlatformCreationParams(params);
    // --- END WebViewController INITIALIZATION ---

    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..addJavaScriptChannel(
        'InAppChannel',
        onMessageReceived: (JavaScriptMessage message) {
          if (Navigator.canPop(context)) {
            Navigator.of(context).pop();
          }
          _onNotificationClosed();
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (url) async {
            await controller.runJavaScript('''
          window.handleClick = function(eventType, lab, val) {
            var message = JSON.stringify({
              event: eventType,
              timestamp: Date.now(),
              data: { url: "", label: lab, value: val }
            });
            InAppChannel.postMessage(message);
          };
        ''');

            await controller.runJavaScript('''
          document.querySelectorAll('video').forEach(function(v) {
            v.controls = false;
            v.removeAttribute('controls'); 
            v.style.pointerEvents = 'none'; 
            v.muted = true;
            v.playsInline = true;
            v.autoplay = true;

            var playPromise = v.play();
            if (playPromise !== undefined) {
              playPromise.catch(function(error) {
                console.log('Autoplay blocked', error);
              });
            }
          });
        ''');
          },
          onNavigationRequest: (request) {
            final url = request.url;
            if (url.startsWith('http')) {
              _handleCta(url);
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
        ),
      )
      ..loadHtmlString(htmlContent);

    // Map align string to Alignment
    final alignment = {
      'top-left': Alignment.topLeft,
      'top-center': Alignment.topCenter,
      'top-right': Alignment.topRight,
      'center-left': Alignment.centerLeft,
      'center-center': Alignment.center,
      'center-right': Alignment.centerRight,
      'bottom-left': Alignment.bottomLeft,
      'bottom-center': Alignment.bottomCenter,
      'bottom-right': Alignment.bottomRight,
    }[align] ?? Alignment.bottomRight;

    // --- START OF INLINE DRAG IMPLEMENTATION ---

    // 1. Define fixed dimensions based on your code (200x200 + 12 margin)
    const floaterHeight = 200.0;
    const floaterWidth = 200.0;
    const floaterMargin = 12.0;

    // 2. Variable to hold and persist the current position (must be mutable outside StatefulBuilder)
    Offset? _currentOffset;

    // Helper function to calculate initial Positioned Offset from Alignment
    Offset _getInitialOffset(Alignment align, Size screenSize) {
      // Total occupied space (floater size + 2 * margin)
      final totalWidth = floaterWidth + 2 * floaterMargin;
      final totalHeight = floaterHeight + 2 * floaterMargin;

      // Calculate top-left X position
      double x = (screenSize.width - totalWidth) * ((align.x + 1) / 2);
      // Calculate top-left Y position
      double y = (screenSize.height - totalHeight) * ((align.y + 1) / 2);

      // Positioned's left/top is relative to the Stack.
      // The margin is applied to the Container's content, effectively pushing the entire block.
      // We add the margin back to align the Container's left/top corner correctly relative to the stack.
      x += floaterMargin;
      y += floaterMargin;

      var addedOffsetX = 0.0;
      var addedOffsetY = 0.0;

      if (finalAlign.contains('bottom')) {
        addedOffsetY = 100.0;
      }
      if (finalAlign.contains('right')) {
        addedOffsetX = 20.0;
      }

      return Offset(x-addedOffsetX, y-addedOffsetY);
    }

    // Display the floater using a transparent dialog
    showDialog(
      context: context,
      barrierDismissible: true,
      // Using a near-transparent color to prevent system blur/grey barrier
      barrierColor: const Color(0x01000000),
      builder: (ctx) => StatefulBuilder(
        builder: (stfContext, setState) {

          // 3. Calculate initial offset once (using context for screen size)
          if (_currentOffset == null) {
            final screenSize = MediaQuery.of(stfContext).size;
            _currentOffset = _getInitialOffset(alignment, screenSize);
          }

          // The core floater content widget
          final floaterContent = Container(
            height: floaterHeight,
            width: floaterWidth,
            margin: const EdgeInsets.all(floaterMargin),
            decoration: const BoxDecoration(
              color: Color(0x00000000),
              // REMOVED: No borderRadius here
            ),
            child:
            // REMOVED: ClipRRect wrapper
            Stack(
              children: [
                /// WebView Content
                Container(
                  color: Colors.transparent,
                  child: WebViewWidget(controller: controller),
                ),
              ],
            ),
          );

          Widget positionedWidget;

          if (draggable) {
            final screenSize = MediaQuery.of(stfContext).size;

            positionedWidget = Positioned(
              left: _currentOffset!.dx,
              top: _currentOffset!.dy,
              child: GestureDetector(
                onPanUpdate: (details) {
                  setState(() {
                    // Update the offset, keeping it within screen bounds
                    _currentOffset = Offset(
                      (_currentOffset!.dx + details.delta.dx).clamp(
                          floaterMargin, // Left bound
                          screenSize.width - floaterWidth - floaterMargin // Right bound
                      ),
                      (_currentOffset!.dy + details.delta.dy).clamp(
                          floaterMargin, // Top bound
                          screenSize.height - floaterHeight - floaterMargin // Bottom bound
                      ),
                    );
                  });
                },
                child: floaterContent,
              ),
            );
          } else {
            // Original non-draggable alignment
            positionedWidget = Align(
              alignment: alignment,
              child: floaterContent,
            );
          }

          return Material(
            type: MaterialType.transparency, // Removes white dialog background
            child: Stack(
              children: [
                positionedWidget, // Either Positioned/GestureDetector or Align
              ],
            ),
          );
        },
      ),
    );
  }



//   // GLOBAL VARIABLE
//   OverlayEntry? _floaterEntry;
//
// // NOTE: You must have a way to manage AppLifecycle.isAppInForeground
// // See the Prerequisite section above.
//
//   void _showFloater(
//       List<dynamic> contentList,
//       BuildContext context, {
//         String align = "bottom-right",
//         bool draggable = false,
//       }) {
//
//     // --- 🛑 CORE RESOLUTION FIX: GUARD CLAUSE 🛑 ---
//     // If the floater is triggered while the app is paused (or coming from background),
//     // this prevents it from being inserted until the app explicitly calls this method
//     // AFTER the AppLifecycleState.resumed state is fully processed.
//     if (!AppLifecycle.isAppInForeground) {
//       debugPrint("❌ Floater prevented: App is not in the foreground.");
//       return;
//     }
//     // ----------------------------------------------
//
//     if (contentList.isEmpty || contentList.first is! String) return;
//
//     // Wrap the entire show logic in a post-frame callback for timing stability.
//     WidgetsBinding.instance.addPostFrameCallback((_) {
//
//       // --- STABILITY FIX 1: Check and remove existing entry ---
//       if (_floaterEntry != null) {
//         _floaterEntry!.remove();
//         _floaterEntry = null;
//         debugPrint("✅ Removed old floater entry before creating a new one.");
//       }
//       // --------------------------------------------------------
//
//       final htmlContent = contentList.first as String;
//
//       // --- WebViewController INITIALIZATION (FIXED FOR 4.4.2) ---
//       PlatformWebViewControllerCreationParams params;
//       if (Platform.isIOS) {
//         params = WebKitWebViewControllerCreationParams(
//           allowsInlineMediaPlayback: true,
//           mediaTypesRequiringUserAction: {},
//         );
//       } else {
//         params = const PlatformWebViewControllerCreationParams();
//       }
//
//       final controller = WebViewController.fromPlatformCreationParams(params);
//       // --- END WebViewController Initialization ---
//
//       controller..setJavaScriptMode(JavaScriptMode.unrestricted)
//         ..setBackgroundColor(const Color(0x00000000))
//         ..setNavigationDelegate(
//           NavigationDelegate(
//             onPageFinished: (url) async {
//               // 1. JS Channel setup (simplified)
//               await controller.runJavaScript('''
//               window.handleClick = function(eventType, lab, val) {
//                 var message = JSON.stringify({
//                   event: eventType,
//                   timestamp: Date.now(),
//                   data: { url: "", label: lab, value: val }
//                 });
//                 // InAppChannel.postMessage(message);
//               };
//             ''');
//
//               // 2. Autoplay and Controls Fix
//               await controller.runJavaScript('''
//               document.querySelectorAll('video').forEach(function(v) {
//                 v.controls = false;
//                 v.removeAttribute('controls');
//                 v.style.pointerEvents = 'none';
//                 v.muted = true;
//                 v.playsInline = true;
//                 v.autoplay = true;
//
//                 var playPromise = v.play();
//                 if (playPromise !== undefined) {
//                   playPromise.catch(function(error) {
//                     console.log('Autoplay blocked', error);
//                   });
//                 }
//               });
//             ''');
//             },
//           ),
//         )
//         ..loadHtmlString(htmlContent);
//
//       final overlay = Navigator.of(context).overlay;
//       if (overlay == null) {
//         debugPrint("❌ No Overlay found in this context!");
//         return;
//       }
//
//       final size = MediaQuery.of(context).size;
//       const double floaterSize = 200.0;
//       const double padding = 16.0;
//
//       // Alignment-based starting position
//       Offset initialOffset;
//       switch (align) {
//         case "top-left":
//           initialOffset = const Offset(padding, padding);
//           break;
//         case "top-right":
//           initialOffset = Offset(size.width - floaterSize - padding, padding);
//           break;
//         case "bottom-left":
//           initialOffset = Offset(padding, size.height - floaterSize - padding);
//           break;
//         case "bottom-right":
//         default:
//           initialOffset = Offset(
//             size.width - floaterSize - padding,
//             size.height - floaterSize - padding,
//           );
//       }
//
//       final positionNotifier = ValueNotifier<Offset>(initialOffset);
//       final showWebView = ValueNotifier(false);
//
//       final entry = OverlayEntry(
//         builder: (ctx) => ValueListenableBuilder<Offset>(
//           valueListenable: positionNotifier,
//           builder: (context, offset, _) {
//             return Positioned(
//               left: offset.dx,
//               top: offset.dy,
//               child: GestureDetector(
//                 onPanUpdate: draggable
//                     ? (details) {
//                   final newOffset = Offset(
//                     offset.dx + details.delta.dx,
//                     offset.dy + details.delta.dy,
//                   );
//                   positionNotifier.value = Offset(
//                     newOffset.dx.clamp(0, size.width - floaterSize),
//                     newOffset.dy.clamp(0, size.height - floaterSize),
//                   );
//                 }
//                     : null,
//                 child: AnimatedOpacity(
//                   opacity: 1,
//                   duration: const Duration(milliseconds: 200),
//                   child: RepaintBoundary(
//                     child: Container(
//                       height: floaterSize,
//                       width: floaterSize,
//                       decoration: BoxDecoration(
//                         color: Colors.transparent,
//                         borderRadius: BorderRadius.circular(16),
//                       ),
//                       child: ClipRRect(
//                         borderRadius: BorderRadius.circular(16),
//                         child: ValueListenableBuilder<bool>(
//                           valueListenable: showWebView,
//                           builder: (context, visible, _) {
//                             if (!visible) return const SizedBox.shrink();
//                             return WebViewWidget(controller: controller);
//                           },
//                         ),
//                       ),
//                     ),
//                   ),
//                 ),
//               ),
//             );
//           },
//         ),
//       );
//
//       // Insert the entry into the overlay
//       overlay.insert(entry);
//       entry.markNeedsBuild();
//
//       // Use a short delay before showing the WebView contents for surface stability
//       Future.delayed(const Duration(milliseconds: 200), () {
//         showWebView.value = true;
//       });
//
//       _floaterEntry = entry;
//     }); // End of addPostFrameCallback
//   }
//
// // --- HIDE FLOATER FUNCTION ---
//   void _hideFloater() {
//     _floaterEntry?.remove();
//     _floaterEntry = null;
//   }



  String _resolveNotificationClickUrl(Map<String, dynamic>? style) {
    if (style == null) {
      return '';
    }
    for (final key in [
      'notification_url',
      'notificationUrl',
      'url',
      'button1_url',
      'button2_url',
    ]) {
      final value = meSendParseString(style[key]);
      if (value.isNotEmpty && _meSendLooksLikeClickUrl(value)) {
        return value;
      }
    }
    return '';
  }

  bool _meSendLooksLikeClickUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null) {
      return false;
    }
    return uri.hasScheme && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  Future<void> _installInAppHandleClickBridge(WebViewController controller) {
    return controller.runJavaScript('''
      window.handleClick = function(eventType, lab, val) {
        var message = JSON.stringify({
          event: eventType,
          timestamp: Date.now(),
          data: { url: "", label: lab, value: val }
        });
        InAppChannel.postMessage(message);
      };
    ''');
  }

  Future<void> _attachEngagementNotificationClickJs(
    WebViewController controller,
    String notificationUrl, {
    bool allowFullAreaFallback = false,
  }) async {
    final url = notificationUrl.trim();
    if (url.isEmpty || !_meSendLooksLikeClickUrl(url)) {
      sdkPrint('Engagement click skipped — no valid notification_url');
      return;
    }

    sdkPrint('Engagement click wired for notification_url: $url');
    final escaped = jsonEncode(url);
    await controller.runJavaScript('''
      (function() {
        var cta = $escaped;
        var selectors = [
          '.banner-image',
          '.banner-media-item',
          '.banner-wrapper',
          '.banner-text',
          '.preview-wrapper',
          '.pop-up-dimensions'
        ];
        function isCtaTarget(el) {
          return !!(el && el.closest && el.closest(
            'a, button, input, .cta, .cta-btn, .banner-cta, [data-cta], [onclick]'
          ));
        }
        function attach(node, skipCta) {
          if (!node || node.dataset.mesendEngagementClick === '1') {
            return;
          }
          node.dataset.mesendEngagementClick = '1';
          node.style.cursor = 'pointer';
          node.addEventListener('click', function(e) {
            if (skipCta && isCtaTarget(e.target)) {
              return;
            }
            e.preventDefault();
            e.stopPropagation();
            if (typeof window.handleClick === 'function') {
              window.handleClick('INAPP_OPEN', 'notification_url', cta);
            }
          });
        }
        var matched = false;
        selectors.forEach(function(sel) {
          document.querySelectorAll(sel).forEach(function(node) {
            matched = true;
            attach(node, false);
          });
        });
        if ($allowFullAreaFallback) {
          attach(document.documentElement, true);
        } else if (!matched) {
          attach(document.body, true);
        }
      })();
    ''');
  }

  Future<void> _handleEngagementNotificationClick({
    required String messageId,
    required String filterId,
    required String notificationUrl,
  }) async {
    final url = notificationUrl.trim();
    if (url.isEmpty || !_meSendLooksLikeClickUrl(url)) {
      return;
    }

    trackInAppEvent(
      messageId: messageId,
      event: 'open',
      filterId: filterId,
      ctaId: url,
      completion: (success) {
        if (success) {
          sdkPrint('Tracked in-app open click successfully');
        } else {
          sdkPrint('Failed to track in-app open click');
        }
      },
    );
    handleIncomingLink(
      url,
      sourceType: 'in_app',
      payload: {
        if (messageId.isNotEmpty) 'messageId': messageId,
      },
    );
    await _handleCta(url);
  }

  String _ensureBannerTransparentHtml(String html) {
    const css = '''
<style id="mesend-banner-overrides">
  html, body {
    background: transparent !important;
    background-color: transparent !important;
  }
  /* Editor preview chrome: these carry the white page fill and the centering
     that box the banner inside its strip. */
  .preview-wrapper,
  .pop-up-dimensions {
    background: transparent !important;
    background-color: transparent !important;
    box-shadow: none !important;
    position: static !important;
    inset: auto !important;
    transform: none !important;
    margin: 0 !important;
    padding: 0 !important;
    width: 100% !important;
    max-width: 100% !important;
  }
  /* The banner surface only needs the layout reset. Its background is set inline
     from `bg_image_url`, and the shorthand above would reset background-image to
     none, leaving the banner blank. */
  .banner-wrapper,
  .banner-text {
    box-shadow: none !important;
    position: static !important;
    inset: auto !important;
    transform: none !important;
    margin: 0 !important;
    padding: 0 !important;
    width: 100% !important;
    max-width: 100% !important;
  }
  .banner-image,
  .banner-media-item {
    cursor: pointer;
  }
</style>
''';
    if (html.contains('<head>')) {
      return html.replaceFirst('<head>', '<head>$css');
    }
    return '$css$html';
  }

  /// Scale oversized PiP HTML so the full creative fits the WebView
  /// instead of clipping at the notch and screen edges.
  static const _pipExpandedFitJavaScript = '''
(function() {
  try {
    var html = document.documentElement;
    var body = document.body;
    if (!html || !body) return;
    html.style.margin = '0';
    html.style.padding = '0';
    html.style.width = '100%';
    html.style.height = '100%';
    html.style.overflow = 'hidden';
    html.style.background = '#000';
    body.style.margin = '0';
    body.style.overflow = 'hidden';
    body.style.background = '#000';
    body.style.transform = 'none';
    body.style.position = 'static';
    var images = document.querySelectorAll('img');
    for (var i = 0; i < images.length; i++) {
      images[i].style.maxWidth = '100%';
      images[i].style.maxHeight = '100%';
      images[i].style.objectFit = 'contain';
      images[i].style.objectPosition = 'center';
    }
    var bw = Math.max(body.scrollWidth, html.scrollWidth, body.offsetWidth);
    var bh = Math.max(body.scrollHeight, html.scrollHeight, body.offsetHeight);
    var vw = window.innerWidth;
    var vh = window.innerHeight;
    if (!bw || !bh || !vw || !vh) return;
    var scale = Math.min(vw / bw, vh / bh);
    if (scale >= 0.999) return;
    body.style.transformOrigin = 'top left';
    body.style.transform = 'scale(' + scale + ')';
    body.style.position = 'absolute';
    body.style.left = ((vw - bw * scale) / 2) + 'px';
    body.style.top = ((vh - bh * scale) / 2) + 'px';
  } catch (e) {}
})();
''';

  /// Same close control on banner, popup, and bottomsheet: 24px circle, 12px X.
  /// Colors come from campaign `templateStyle`:
  /// December: `cross_color`, `cross_bg_color`, `cross_border_color`
  /// Newer aliases: `close_button_icon_color`, `close_button_background_color`
  Widget _inAppCloseButton({
    required VoidCallback onPressed,
    Map<String, dynamic>? templateStyle,
  }) {
    final iconColor = _styleColor(
      templateStyle,
      const ['cross_color', 'close_button_icon_color'],
      Colors.white,
    );
    final backgroundColor = _styleColor(
      templateStyle,
      const ['cross_bg_color', 'close_button_background_color'],
      Colors.black54,
    );
    final borderColor = _nullableStyleColor(
      templateStyle,
      const ['cross_border_color'],
    );

    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        color: backgroundColor,
        shape: BoxShape.circle,
        border: borderColor == null ? null : Border.all(color: borderColor, width: 1),
      ),
      child: IconButton(
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(),
        icon: Icon(Icons.close, color: iconColor, size: 12),
        onPressed: onPressed,
      ),
    );
  }

  Color _styleColor(
    Map<String, dynamic>? style,
    List<String> keys,
    Color fallback,
  ) {
    return _nullableStyleColor(style, keys) ?? fallback;
  }

  Color? _nullableStyleColor(Map<String, dynamic>? style, List<String> keys) {
    if (style == null) return null;
    for (final key in keys) {
      final parsed = _parseHexColor(meSendParseString(style[key]));
      if (parsed != null) return parsed;
    }
    return null;
  }

  Color? _parseHexColor(String raw) {
    var hex = raw.trim();
    if (hex.isEmpty) return null;
    if (hex.startsWith('0x') || hex.startsWith('0X')) {
      hex = hex.substring(2);
    } else if (hex.startsWith('#')) {
      hex = hex.substring(1);
    }
    if (hex.length == 6) hex = 'FF$hex';
    if (hex.length != 8) return null;
    final value = int.tryParse(hex, radix: 16);
    if (value == null) return null;
    return Color(value);
  }

  void _showBanner(
      List<dynamic> contentList,
      String messageId,
      String filterId,
      BuildContext context, {
        Map<String, dynamic>? templateStyle,
        String align = "top",
      }) {
    sdkPrint("Show Banner Called");

    String htmlContent = '';
    String imageUrl = '';
    for (final item in contentList) {
      if (item is! String) continue;
      if (item.contains('<html') || item.contains('<div') || item.contains('<img')) {
        htmlContent = item;
        break;
      }
      if (item.startsWith('http') &&
          (item.endsWith('.png') ||
              item.endsWith('.jpg') ||
              item.endsWith('.jpeg') ||
              item.endsWith('.gif') ||
              item.endsWith('.webp'))) {
        imageUrl = item;
        break;
      }
    }
    if (htmlContent.isEmpty && imageUrl.isEmpty && contentList.isNotEmpty && contentList.first is String) {
      htmlContent = contentList.first as String;
    }
    if (htmlContent.isEmpty && imageUrl.isEmpty) {
      sdkPrint("No banner HTML found.");
      return;
    }

    final notificationClickUrl = _resolveNotificationClickUrl(templateStyle);
    late final Widget contentWidget;

    if (htmlContent.isNotEmpty) {
      final preparedHtml = _ensureBannerTransparentHtml(
        htmlContent.replaceAll(
          '[[ALIGN]]',
          align == 'bottom' ? 'banner-bottom' : 'banner-top',
        ),
      );
      late final PlatformWebViewControllerCreationParams params;
      if (Platform.isIOS) {
        params = WebKitWebViewControllerCreationParams(
          allowsInlineMediaPlayback: true,
        );
      } else {
        params = const PlatformWebViewControllerCreationParams();
      }
      final controller = WebViewController.fromPlatformCreationParams(params);
      controller
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0x00000000))
        ..addJavaScriptChannel(
          'InAppChannel',
          onMessageReceived: (JavaScriptMessage message) {
            _handleJsMessage(message.message, messageId, filterId);
            if (Navigator.canPop(context)) {
              Navigator.of(context).pop();
            }
            _onNotificationClosed();
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (url) async {
              await _installInAppHandleClickBridge(controller);
              await _attachEngagementNotificationClickJs(
                controller,
                notificationClickUrl,
                allowFullAreaFallback: true,
              );
            },
            onNavigationRequest: (request) {
              final url = request.url;
              if (url.startsWith('http')) {
                _handleCta(url);
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
          ),
        )
        ..loadHtmlString(preparedHtml);
      contentWidget = WebViewWidget(controller: controller);
    } else {
      final imageWidget = Image.network(
        imageUrl,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, error, stackTrace) =>
            const Center(child: Text("Failed to load image")),
      );
      if (notificationClickUrl.isNotEmpty) {
        contentWidget = GestureDetector(
          onTap: () async {
            await _handleEngagementNotificationClick(
              messageId: messageId,
              filterId: filterId,
              notificationUrl: notificationClickUrl,
            );
            if (Navigator.canPop(context)) {
              Navigator.of(context).pop();
            }
            _onNotificationClosed();
          },
          child: imageWidget,
        );
      } else {
        contentWidget = imageWidget;
      }
    }

    sdkPrint("show banner");

    showDialog(
      context: context,
      useSafeArea: false,
      barrierDismissible: true,
      barrierColor: Colors.transparent,
      builder: (dialogContext) {
        final safe = MediaQuery.paddingOf(dialogContext);
        final isBottom = align == 'bottom';
        return Material(
          type: MaterialType.transparency,
          child: Stack(
            children: [
              Positioned(
                top: isBottom ? null : safe.top,
                bottom: isBottom ? safe.bottom : null,
                left: 0,
                right: 0,
                height: 100,
                child: Stack(
                  children: [
                    Positioned.fill(child: contentWidget),
                    Positioned(
                      top: 4,
                      right: 4,
                      child: _inAppCloseButton(
                        templateStyle: templateStyle,
                        onPressed: () {
                          trackInAppEvent(
                            messageId: messageId,
                            event: "dismissed",
                            completion: (success) {},
                          );
                          Navigator.of(dialogContext).pop();
                          _onNotificationClosed();
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }


  void _showPopupRoadblock(
    List<dynamic> contentList,
    String messageId,
    String filterId,
    BuildContext context, {
    Map<String, dynamic>? templateStyle,
    bool containCreative = false,
  }) {
    String htmlContent = '';
    String imageUrl = '';
    final notificationClickUrl = _resolveNotificationClickUrl(templateStyle);

    // Determine if the content is HTML or an image
    for (var item in contentList) {
      if (item is String) {
        if (item.contains('<html')) {
          htmlContent = item;
          break;
        } else if (item.startsWith('http') &&
            (item.endsWith('.png') ||
                item.endsWith('.jpg') ||
                item.endsWith('.jpeg') ||
                item.endsWith('.gif') ||
                item.endsWith('.webp'))) {
          imageUrl = item;
          break;
        }
      }
    }

    if (htmlContent.isEmpty && imageUrl.isEmpty) {
      debugPrint("❌ No valid content (HTML or image) found.");
      return;
    }

    Widget contentWidget;

    if (htmlContent.isNotEmpty) {
      // 1️⃣ Create platform-specific params
      late final PlatformWebViewControllerCreationParams params;

      if (Platform.isIOS) {
        // iOS: WebKit-specific params
        params = WebKitWebViewControllerCreationParams(
          allowsInlineMediaPlayback: true, // ✅ allow inline
        );
      } else {
        // Android / default
        params = const PlatformWebViewControllerCreationParams();
      }

// 2️⃣ Create controller
      final controller = WebViewController.fromPlatformCreationParams(params);

      controller
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0x00000000))
        ..addJavaScriptChannel(
          'InAppChannel',
          onMessageReceived: (JavaScriptMessage message) {
            _handleJsMessage(message.message, messageId, filterId);
            Navigator.of(context).pop();
            _onNotificationClosed();
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (url) async {
              await _installInAppHandleClickBridge(controller);
              await _attachEngagementNotificationClickJs(
                controller,
                notificationClickUrl,
                allowFullAreaFallback: true,
              );
              if (containCreative) {
                await controller.runJavaScript(_pipExpandedFitJavaScript);
              }

              // Autoplay video fix
              await controller.runJavaScript('''
  document.querySelectorAll('video').forEach(function(v) {
    // Remove poster and controls
    v.removeAttribute('poster');
    v.controls = false;
    v.muted = true;
    v.playsInline = true;
    v.autoplay = true;

    // Force reload to clear poster frame (important on Android WebView)
    try {
      v.load();
      v.currentTime = 0;
    } catch (e) {
      console.log('Video reload error', e);
    }

    // Start playing (catch autoplay block)
    var playPromise = v.play();
    if (playPromise !== undefined) {
      playPromise.catch(function(error) {
        console.log('Autoplay blocked', error);
      });
    }

    // Optional: keep removing poster if re-added by scripts
    const observer = new MutationObserver(function(mutations) {
      mutations.forEach(function(m) {
        if (m.attributeName === 'poster') {
          v.removeAttribute('poster');
        }
      });
    });
    observer.observe(v, { attributes: true });
  });
''');
            },
            onNavigationRequest: (request) {
              final url = request.url;
              if (url.startsWith('http')) {
                _handleCta(url);
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
          ),
        )
        ..loadHtmlString(htmlContent);



      contentWidget = WebViewWidget(controller: controller);
    } else {
      final imageWidget = Image.network(
        imageUrl,
        fit: containCreative ? BoxFit.contain : BoxFit.cover,
        alignment: Alignment.center,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, error, stackTrace) =>
            const Center(child: Text("Failed to load image")),
      );
      if (notificationClickUrl.isNotEmpty) {
        contentWidget = GestureDetector(
          onTap: () async {
            await _handleEngagementNotificationClick(
              messageId: messageId,
              filterId: filterId,
              notificationUrl: notificationClickUrl,
            );
            if (Navigator.canPop(context)) {
              Navigator.of(context).pop();
            }
            _onNotificationClosed();
          },
          child: imageWidget,
        );
      } else {
        contentWidget = imageWidget;
      }
    }

    // Edge-to-edge overlay. Default showDialog + SafeArea keeps the expanded
    // PiP as a centered card on iOS, with the host UI still visible around it.
    showDialog(
      context: context,
      useSafeArea: false,
      barrierDismissible: false,
      barrierColor: Colors.black,
      builder: (BuildContext dialogContext) {
        final size = MediaQuery.sizeOf(dialogContext);
        final safe = MediaQuery.paddingOf(dialogContext);
        return Dialog.fullscreen(
          backgroundColor: Colors.black,
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(
                  child: Padding(
                    padding: containCreative
                        ? EdgeInsets.fromLTRB(
                            safe.left,
                            safe.top,
                            safe.right,
                            safe.bottom,
                          )
                        : EdgeInsets.zero,
                    child: contentWidget,
                  ),
                ),
              Positioned(
                top: MediaQuery.paddingOf(dialogContext).top + 8,
                right: 16,
                child: _inAppCloseButton(
                  templateStyle: templateStyle,
                  onPressed: () {
                    trackInAppEvent(
                      messageId: messageId,
                      event: "dismissed",
                      completion: (success) {},
                    );
                    Navigator.of(dialogContext).pop();
                    _onNotificationClosed();
                  },
                ),
              ),
            ],
            ),
          ),
        );
      },
    );
  }


  void _showBottomSheetBanner(
      List<dynamic> contentList,
      String messageId,
      String filterId,
      BuildContext context, {
      Map<String, dynamic>? templateStyle,
      }) async {
    String htmlContent = '';
    String imageUrl = '';
    final notificationClickUrl = _resolveNotificationClickUrl(templateStyle);

    // Determine if the content is HTML or an image
    for (var item in contentList) {
      if (item is String) {
        if (item.contains('<html')) {
          htmlContent = item;
          break;
        } else if (item.startsWith('http') &&
            (item.endsWith('.png') ||
                item.endsWith('.jpg') ||
                item.endsWith('.jpeg') ||
                item.endsWith('.gif') ||
                item.endsWith('.webp'))) {
          imageUrl = item;
          break;
        }
      }
    }

    if (htmlContent.isEmpty && imageUrl.isEmpty) {
      debugPrint("❌ No valid content (HTML or image) found.");
      return;
    }

    Widget contentWidget;

    // --- START WebViewController INITIALIZATION (FIXED FOR 4.4.2) ---
    PlatformWebViewControllerCreationParams params;
    if (Platform.isIOS) {
      // 1. Define the parameters directly on the WebKitWebViewControllerCreationParams
      // This structure is compatible with webview_flutter 4.4.2 and fixes the errors.
      params = WebKitWebViewControllerCreationParams(
        // CRITICAL FIX: Set allowsInlineMediaPlayback to true at creation
        // This prevents the video from going fullscreen on iOS.
        allowsInlineMediaPlayback: true,
        // Allows autoplay for ALL media types (resolves the 'none' error)
        mediaTypesRequiringUserAction: {},
      );
    } else {
      // 2. Use the default configuration for other platforms
      params = const PlatformWebViewControllerCreationParams();
    }

    // 3. Create the controller using the platform parameters
    final controller = WebViewController.fromPlatformCreationParams(params);
    // --- END WebViewController INITIALIZATION ---

    if (htmlContent.isNotEmpty) {

      controller
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0x00000000))
        ..addJavaScriptChannel(
          'InAppChannel',
          onMessageReceived: (JavaScriptMessage message) {
            _handleJsMessage(message.message, messageId, filterId);
            Navigator.of(context).pop();
            _onNotificationClosed();
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (url) async {
              await _installInAppHandleClickBridge(controller);
              await _attachEngagementNotificationClickJs(
                controller,
                notificationClickUrl,
                allowFullAreaFallback: true,
              );

              // Autoplay, Controls, and Fullscreen Fix (JS injection)
              await controller.runJavaScript('''
              document.querySelectorAll('video').forEach(function(v) {
                // Remove or override poster
                v.removeAttribute('poster'); 
                
                // Set all required attributes and properties
                v.muted = true;
                v.playsInline = true;
                v.autoplay = true;

                // **Aggressive control removal**
                v.controls = false; 
                v.removeAttribute('controls');
                
                // **Prevents the video from being a tap target for native controls/fullscreen**
                v.style.pointerEvents = 'none';

                var playPromise = v.play();
                if (playPromise !== undefined) {
                  playPromise.catch(function(error) {
                    console.log('Autoplay blocked', error);
                  });
                }
              });
            ''');

              // Viewport fix for iOS
              if (Platform.isIOS) {
                await controller.runJavaScript('''
                if (!document.querySelector('meta[name=viewport]')) {
                  var meta = document.createElement('meta');
                  meta.name = 'viewport';
                  meta.content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no';
                  document.head.appendChild(meta);
                }
              ''');
              }
            },
            onNavigationRequest: (request) {
              final url = request.url;
              if (url.startsWith('http')) {
                _handleCta(url);
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
          ),
        )
        ..loadHtmlString(htmlContent);

      contentWidget = WebViewWidget(controller: controller);
    } else {
      final imageWidget = Image.network(
        imageUrl,
        fit: BoxFit.contain,
        errorBuilder: (context, error, stackTrace) =>
            const Center(child: Text("Failed to load image")),
      );
      if (notificationClickUrl.isNotEmpty) {
        contentWidget = GestureDetector(
          onTap: () async {
            await _handleEngagementNotificationClick(
              messageId: messageId,
              filterId: filterId,
              notificationUrl: notificationClickUrl,
            );
            if (Navigator.canPop(context)) {
              Navigator.of(context).pop();
            }
            _onNotificationClosed();
          },
          child: imageWidget,
        );
      } else {
        contentWidget = imageWidget;
      }
    }

    // Show the bottom sheet
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (BuildContext context) {
        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          maxChildSize: 0.9,
          minChildSize: 0.3,
          expand: false,
          builder: (context, scrollController) {
            return Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: SizedBox.expand(
                      child: contentWidget,
                    ),
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: _inAppCloseButton(
                      templateStyle: templateStyle,
                      onPressed: () {
                        trackInAppEvent(
                          messageId: messageId,
                          event: "dismissed",
                          completion: (success) {},
                        );
                        Navigator.of(context).pop();
                        _onNotificationClosed();
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }




  void _handleJsMessage(String body,String messageId,String filterId) async {
    debugPrint("📩 JS → Flutter message: $body");

    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) {
        return;
      }

      final eventType = meSendParseString(decoded['event']).toUpperCase();
      final ctaId = meSendParseString(decoded['data']?['value']);
      if (ctaId.isEmpty) {
        return;
      }

      if (eventType == 'INAPP_OPEN' || eventType == 'OPEN') {
        await _handleEngagementNotificationClick(
          messageId: messageId,
          filterId: filterId,
          notificationUrl: ctaId,
        );
        return;
      }

      await _handleCta(ctaId);
      trackInAppEvent(
        messageId: messageId,
        event: 'cta',
        filterId: filterId,
        ctaId: ctaId,
        completion: (success) {
          if (success) {
            sdkPrint('Tracked in-app CTA successfully');
          } else {
            sdkPrint('Failed to track in-app CTA');
          }
        },
      );
    } catch (e) {
      debugPrint("❌ Failed to parse JS message: $e");
    }
  }

  Future<void> _handleCta(String ctaId) async {
    try {
      final uri = Uri.tryParse(ctaId);
      if (uri != null && (uri.isScheme("http") || uri.isScheme("https"))) {
        if (!meSendIsCtaUrlAllowed(uri)) {
          sdkPrint('PushApp: blocked CTA URL (not allowed): $uri');
          return;
        }
        if (await canLaunchUrl(uri)) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
      } else {
        debugPrint("📍 CTA String ID: $ctaId (non-URL)");
        // TODO: handle internal CTA actions here (e.g., navigate to screen)
      }
    } catch (e) {
      debugPrint("❌ Failed to handle CTA: $e");
    }
  }

  Future<void> trackInAppEvent({
    required String messageId,
    required String event,
    String? filterId,
    String? ctaId,
    required void Function(bool success) completion,
  }) async {
    if (!_ensureDeviceRegistered('trackInAppEvent')) {
      return;
    }
    final url = Uri.parse('$serverUrl/pushapp/api/v1/notification/in-app/track');
    sdkPrint("trackInAppEvent → $url");

    try {
      // Get device headers
      final deviceHeaders = await getDeviceHeaders();

      final requestHeaders = {
        'Content-Type': 'application/json',
        ...deviceHeaders,
      };

      // Build request body
      final body = <String, dynamic>{
        'messageId': messageId,
        'event': event,
      };

      if (filterId != null) body['filterId'] = filterId;
      if (ctaId != null) body['data'] = {'ctaId': ctaId};

      final jsonBody = jsonEncode(body);
      sdkPrint("Payload for in-app track:\n$jsonBody");

      // Send API request
      final response = await _meSendHttpPost(
        url,
        headers: requestHeaders,
        body: jsonBody,
        label: 'in_app_track',
      );

      if (response.statusCode >= 200 && response.statusCode < 300) {
        completion(true);
      } else {
        sdkPrint("Failed response: ${response.body}");
        completion(false);
      }
    } on DeviceRegistrationPendingException {
      rethrow;
    } catch (e) {
      sdkPrint("In-app track request failed: $e");


      completion(false);
    }
  }
}
