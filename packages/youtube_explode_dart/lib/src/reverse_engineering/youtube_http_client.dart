import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../exceptions/exceptions.dart';
import '../extensions/helpers_extension.dart';
import '../retry.dart';
import '../videos/streams/mixins/hls_stream_info.dart';
import '../videos/streams/streams.dart';
import 'hls_manifest.dart';

/// HttpClient wrapper for YouTube
class YoutubeHttpClient extends http.BaseClient {
  final http.Client _httpClient;
  static final _logger = Logger('YoutubeExplode.HttpClient');

  // Flag to interrupt receiving stream.
  bool _closed = false;

  bool get closed => _closed;

  static const Map<String, String> defaultHeaders = {
    'user-agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.7827.232 Safari/537.36',
    'cookie': 'SOCS=CAI; CONSENT=YES+cb',
    'accept':
        'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.9',
    'accept-language': 'en-US,en;q=0.5',
  };

  /// For any custom YoutubeHttpClient to override headers easily
  Map<String, String> get headers => defaultHeaders;

  /// Initialize an instance of [YoutubeHttpClient]
  YoutubeHttpClient([http.Client? httpClient])
      : _httpClient = httpClient ?? http.Client();

  /// Throws if something is wrong with the response.
  void _validateResponse(http.BaseResponse response, int statusCode) {
    if (_closed) return;

    final request = response.request;

    if (request != null &&
        request.url.host.endsWith('.google.com') &&
        request.url.path.startsWith('/sorry/')) {
      throw RequestLimitExceededException.httpRequest(response);
    }

    if (statusCode >= 500) {
      throw TransientFailureException.httpRequest(response);
    }

    if (statusCode == 429) {
      throw RequestLimitExceededException.httpRequest(response);
    }

    if (statusCode >= 400) {
      throw FatalFailureException.httpRequest(response);
    }
  }

  ///
  Future<String> getString(
    dynamic url, {
    Map<String, String> headers = const {},
    bool validate = true,
  }) async {
    final response =
        await get(url is String ? Uri.parse(url) : url, headers: headers);
    if (_closed) throw HttpClientClosedException();

    if (validate) {
      _validateResponse(response, response.statusCode);
    }

    return response.body;
  }

  @override
  Future<http.Response> get(
    Uri url, {
    Map<String, String>? headers = const {},
    bool validate = false,
  }) async {
    final response = await super.get(url, headers: headers);
    if (_closed) throw HttpClientClosedException();

    if (validate) {
      _validateResponse(response, response.statusCode);
    }

    //final now = DateTime.now();
    //_log(response.body,
    //    '${now.minute}.${now.second}.${now.millisecond}-${url.pathSegments.last}-GET');

    return response;
  }

  @override
  Future<http.Response> post(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    bool validate = false,
  }) async {
    final response =
        await super.post(url, headers: headers, body: body, encoding: encoding);
    if (_closed) throw HttpClientClosedException();

    if (validate) {
      _validateResponse(response, response.statusCode);
    }
    return response;
  }

  ///
  Future<String> postString(
    dynamic url, {
    Map<String, dynamic>? body,
    Map<String, String> headers = const {},
    bool validate = true,
  }) async {
    assert(url is String || url is Uri);
    if (url is String) {
      url = Uri.parse(url);
    }
    final response = await post(url, headers: headers, body: json.encode(body));
    if (_closed) throw HttpClientClosedException();

    if (validate) {
      _validateResponse(response, response.statusCode);
    }

    return response.body;
  }

  Stream<List<int>> getStream(
    StreamInfo streamInfo, {
    Map<String, String> headers = const {},
    bool validate = true,
    int start = 0,
    int errorCount = 0,
    required StreamClient streamClient,
  }) {
    if (streamInfo is HlsStreamInfo) {
      return _getHlsStream(streamInfo);
    }
    final abort = Completer<void>();
    var cancelled = false;
    StreamSubscription<List<int>>? subscription;
    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        final stream = streamInfo.fragments.isNotEmpty
            ? _getFragmentedStream(
                streamInfo,
                headers: headers,
                validate: validate,
                abort: abort.future,
                isCancelled: () => cancelled,
              )
            : _getStream(
                streamInfo,
                streamClient: streamClient,
                headers: headers,
                validate: validate,
                start: start,
                errorCount: errorCount,
                abort: abort.future,
                isCancelled: () => cancelled,
              );
        subscription = stream.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () {
        cancelled = true;
        if (!abort.isCompleted) abort.complete();
        return subscription?.cancel();
      },
    );
    return controller.stream;
  }

  Stream<List<int>> _getFragmentedStream(
    StreamInfo streamInfo, {
    Map<String, String> headers = const {},
    bool validate = true,
    required Future<void> abort,
    required bool Function() isCancelled,
  }) async* {
    final url = streamInfo.url;
    for (final fragment in streamInfo.fragments) {
      if (_closed) throw HttpClientClosedException();
      var attempts = 0;
      while (!isCancelled()) {
        try {
          final request = http.AbortableRequest(
            'get',
            Uri.parse(url.toString() + fragment.path),
            abortTrigger: abort,
          )..headers.addAll(headers);
          final response = await send(request);
          if (validate) {
            try {
              _validateResponse(response, response.statusCode);
            } catch (_) {
              await response.stream.listen(null).cancel();
              rethrow;
            }
          }
          final bytes = BytesBuilder(copy: false);
          await for (final data
              in _responseChunks(response.stream, abort, isCancelled)) {
            bytes.add(data);
          }
          if (isCancelled()) return;
          yield bytes.takeBytes();
          break;
        } on http.RequestAbortedException {
          if (!isCancelled()) rethrow;
          return;
        } on HttpClientClosedException {
          rethrow;
        } on Exception {
          if (isCancelled()) return;
          if (++attempts > 5) rethrow;
          await Future.any([
            Future<void>.delayed(const Duration(milliseconds: 500)),
            abort,
          ]);
        }
      }
    }
  }

  Stream<List<int>> _getStream(
    StreamInfo streamInfo, {
    Map<String, String> headers = const {},
    bool validate = true,
    int start = 0,
    int errorCount = 0,
    required StreamClient streamClient,
    required Future<void> abort,
    required bool Function() isCancelled,
  }) async* {
    var url = streamInfo.url;
    var bytesCount = start;
    while (
        !_closed && !isCancelled() && bytesCount < streamInfo.size.totalBytes) {
      try {
        final from = bytesCount;
        final remaining = streamInfo.size.totalBytes - bytesCount;
        final length = streamInfo.isThrottled && remaining > 10379935
            ? 10379935
            : remaining;
        final to = bytesCount + length - 1;

        final request = http.AbortableRequest(
          'get',
          url.queryParameters['c'] == 'ANDROID'
              ? url
              : url.setQueryParam('range', '$from-$to'),
          abortTrigger: abort,
        );
        if (url.queryParameters['c'] == 'ANDROID') {
          request.headers['Range'] = 'bytes=$from-$to';
        }
        request.headers.addAll(headers);
        final response = await send(request);
        if (validate) {
          try {
            _validateResponse(response, response.statusCode);
          } on FatalFailureException {
            await response.stream.listen(null).cancel();
            final newManifest = await Future.any([
              streamClient.getManifest(streamInfo.videoId),
              abort.then((_) => null),
            ]);
            if (newManifest == null) return;
            final stream = newManifest.streams
                .firstWhereOrNull((e) => e.tag == streamInfo.tag);
            if (stream == null) {
              _logger.severe(
                  'Error: Could not find the stream in the new manifest (due to Youtube error)');
              rethrow;
            }
            url = stream.url;
            throw http.ClientException('Stream URL expired', url);
          } catch (_) {
            await response.stream.listen(null).cancel();
            rethrow;
          }
        }
        await for (final data
            in _responseChunks(response.stream, abort, isCancelled)) {
          if (data.length > streamInfo.size.totalBytes - bytesCount) {
            throw http.ClientException(
                'Stream exceeded its expected size', url);
          }
          bytesCount += data.length;
          yield data;
        }
        if (isCancelled()) return;
        if (bytesCount <= to && bytesCount < streamInfo.size.totalBytes) {
          throw http.ClientException(
              'Stream ended before its requested range', url);
        }
        errorCount = 0;
      } on HttpClientClosedException {
        rethrow;
      } on http.RequestAbortedException {
        if (!isCancelled()) rethrow;
        return;
      } on Exception {
        if (isCancelled()) return;
        if (++errorCount > 5) rethrow;
        await Future.any([
          Future<void>.delayed(const Duration(milliseconds: 500)),
          abort,
        ]);
      }
    }
    if (_closed && !isCancelled() && bytesCount < streamInfo.size.totalBytes) {
      throw HttpClientClosedException();
    }
  }

  Stream<List<int>> _responseChunks(
    Stream<List<int>> response,
    Future<void> abort,
    bool Function() isCancelled,
  ) async* {
    final iterator = StreamIterator(response);
    StreamIterator<List<int>>? activeIterator = iterator;
    final abortCleanup = abort.then<({Object error, StackTrace stack})?>(
      (_) async {
        try {
          await activeIterator?.cancel();
          return null;
        } catch (error, stack) {
          return (error: error, stack: stack);
        }
      },
    );
    try {
      while (await iterator.moveNext()) {
        if (isCancelled()) return;
        yield iterator.current;
      }
    } finally {
      await iterator.cancel();
      activeIterator = null;
      if (isCancelled()) {
        final error = await abortCleanup;
        if (error != null) {
          Error.throwWithStackTrace(error.error, error.stack);
        }
      }
    }
  }

  ///
  Future<int?> getContentLength(
    dynamic url, {
    Map<String, String> headers = const {},
    bool validate = true,
  }) async {
    final response = await head(url, headers: headers);
    if (_closed) throw HttpClientClosedException();

    if (validate) {
      _validateResponse(response, response.statusCode);
    }

    return int.tryParse(response.headers['content-length'] ?? '');
  }

  Future<JsonMap> sendContinuation(
    String action,
    String token, {
    Map<String, String>? headers,
    bool validate = false,
  }) async =>
      sendPost(
        action,
        {'continuation': token},
        headers: headers,
        validate: validate,
      );

  /// Sends a call to the youtube api endpoint.
  ///
  /// [validate] defaults to `false` to preserve existing behavior for
  /// callers that don't expect a thrown [RequestLimitExceededException] or
  /// [FatalFailureException]; pass `true` to have those raised instead of
  /// silently returning whatever body the server sent back.
  Future<JsonMap> sendPost(
    String action,
    Map<String, dynamic> data, {
    Map<String, String>? headers,
    bool validate = false,
  }) {
    assert(action == 'next' || action == 'browse' || action == 'search');

    final url = Uri.parse(
      'https://www.youtube.com/youtubei/v1/$action?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
    );

    final body = {
      'context': const {
        'client': {
          'browserName': 'Chrome',
          'browserVersion': '149.0.7827.232',
          'clientFormFactor': 'UNKNOWN_FORM_FACTOR',
          'clientName': "WEB",
          'clientVersion': "2.20260708.00.00",
        },
      },
      ...data,
    };

    return retry<JsonMap>(this, () async {
      final raw = await post(
        url,
        body: json.encode(body),
        headers: headers,
        validate: validate,
      );
      if (_closed) throw HttpClientClosedException();

      //final now = DateTime.now();
      //_log(raw.body,
      //    '${now.minute}.${now.second}.${now.millisecond}-$action-POST');
      final decoded = json.decode(raw.body);
      if (validate && decoded is Map<String, dynamic>) {
        // An error payload can arrive with a 200 status; it is not a result.
        final error = decoded['error'];
        final code = error is Map ? error['code'] : null;
        if (code is int && code >= 400) {
          final message = error['message']?.toString() ?? 'HTTP $code';
          if (code == 429) {
            throw RequestLimitExceededException(message);
          }
          if (code >= 500) {
            throw TransientFailureException(message);
          }
          throw FatalFailureException(message, code);
        }
      }
      return decoded;
    });
  }

  Stream<List<int>> _getHlsStream(HlsStreamInfo stream) async* {
    final videoIndex = await getString(stream.url);
    final video = HlsManifest.parseVideoSegments(videoIndex);
    for (final segment in video) {
      final data = await get(Uri.parse(segment.url));
      yield data.bodyBytes;
    }
  }

  @override
  void close() {
    _closed = true;
    _httpClient.close();
  }

  //void _log(String str, String filename) {
  //  Directory('requests').createSync();
  //  File('requests/$filename.json')
  //      .writeAsStringSync('${StackTrace.current}\n$str');
  //}

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw HttpClientClosedException();

    // Apply default headers if they are not already present
    headers.forEach((key, value) {
      if (request.headers[key] == null) {
        request.headers[key] = headers[key]!;
      }
    });

    _logger.fine('Sending request: $request', null, StackTrace.current);
    _logger.finer('Request headers: ${request.headers}');
    if (request is http.Request) {
      _logger.finer('Request body: ${request.body}');
    }
    return _httpClient.send(request);
  }
}
