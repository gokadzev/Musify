import 'dart:convert';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/youtube_music/play_threshold_tracker.dart';
import 'package:musify/services/youtube_music/ytm_account_service.dart';
import 'package:musify/services/youtube_music/ytm_client.dart';
import 'package:musify/services/youtube_music/ytm_history_service.dart';
import 'package:musify/services/youtube_music/ytm_session.dart';

const _cookie = 'HSID=h; SAPISID=abcDEF/123; __Secure-3PAPISID=other; SID=s';

const _session = YtmSession(cookie: _cookie, visitorData: 'visitor');

class _MemoryStore implements YtmSessionStore {
  String? value;
  @override
  Future<void> delete() async => value = null;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String value) async => this.value = value;
}

class _MemoryQueue implements PendingPlayStore {
  List<PendingPlay> saved = [];
  @override
  List<PendingPlay> load() => List.of(saved);
  @override
  Future<void> save(List<PendingPlay> plays) async => saved = plays;
}

Map<String, dynamic> _playerAnswer({bool loggedIn = true, String? url}) => {
  'responseContext': {
    'serviceTrackingParams': [
      {
        'service': 'GFEEDBACK',
        'params': [
          {'key': 'logged_in', 'value': loggedIn ? '1' : '0'},
        ],
      },
    ],
  },
  'playbackTracking': {
    'videostatsPlaybackUrl': {
      'baseUrl': url ?? 'https://s.youtube.com/api/stats/playback?ns=yt&el=detailpage&cpn=old&docid=x',
    },
  },
};

void main() {
  group('session helpers', () {
    test('SAPISIDHASH matches the web client formula', () {
      expect(
        sapisidHash('abcDEF/123', timestampSeconds: 1700000000),
        'SAPISIDHASH 1700000000_a7ca805bfb7d44212f4eb3f5e51d74ed968bb718',
      );
    });

    test('SAPISID is preferred, then the secure variants', () {
      expect(sapisidFromCookie(_cookie), 'abcDEF/123');
      expect(sapisidFromCookie('__Secure-1PAPISID=one; x=y'), 'one');
      expect(sapisidFromCookie('SID=s'), isNull);
      expect(parseCookieHeader('a=1; b=x=y;;  c = 3 '), {
        'a': '1',
        'b': 'x=y',
        'c': '3',
      });
    });

    test('a brand account is read from DATASYNC_ID', () {
      expect(
        const YtmSession(
          cookie: _cookie,
          visitorData: 'v',
          dataSyncId: 'user||',
        ).pageId,
        isNull,
      );
      expect(
        const YtmSession(
          cookie: _cookie,
          visitorData: 'v',
          dataSyncId: 'page||user',
        ).pageId,
        'page',
      );
    });

    test('sessions survive encoding and reject junk', () {
      const session = YtmSession(
        cookie: _cookie,
        visitorData: 'v',
        authUser: '1',
        dataSyncId: 'page||user',
        accountName: 'Name',
      );
      final decoded = YtmSession.decode(session.encode())!;
      expect(decoded.cookie, _cookie);
      expect(decoded.authUser, '1');
      expect(decoded.pageId, 'page');
      expect(decoded.accountName, 'Name');
      expect(YtmSession.decode('not json'), isNull);
      expect(
        YtmSession.decode(jsonEncode({'cookie': 'SID=1', 'visitorData': 'v'})),
        isNull,
      );
    });

    test('refreshed cookies replace only the ones the session holds', () {
      const header =
          '__Secure-1PSIDTS=new; Domain=.youtube.com; Expires=Wed, 09 Jun 2027 10:18:14 GMT; Path=/; Secure; HttpOnly,'
          'YSC=abc; Path=/,SID=s2; Path=/';
      final merged = mergeSetCookie(
        'SID=s; __Secure-1PSIDTS=old; SAPISID=p',
        header,
      );
      expect(parseCookieHeader(merged), {
        'SID': 's2',
        '__Secure-1PSIDTS': 'new',
        'SAPISID': 'p',
      });
      expect(mergeSetCookie('SID=s', null), 'SID=s');
      expect(mergeSetCookie('SID=s', 'SID=; Max-Age=0'), 'SID=s');
    });

    test('cpn is 16 web-safe characters', () {
      final cpn = generateCpn(Random(1));
      expect(cpn, matches(RegExp(r'^[A-Za-z0-9_-]{16}$')));
    });

    test('only YouTube video ids that are not live are eligible', () {
      expect(isEligibleSong(ytid: 'dQw4w9WgXcQ'), isTrue);
      expect(isEligibleSong(ytid: 'dQw4w9WgXcQ', isLive: true), isFalse);
      expect(isEligibleSong(ytid: 'r_cap_london'), isFalse);
      expect(isEligibleSong(ytid: '/storage/emulated/0/a.mp3'), isFalse);
      expect(isEligibleSong(ytid: null), isFalse);
    });
  });

  group('client', () {
    test('headers carry the cookie, hash, visitor and brand page', () {
      final client = YtmClient(
        const YtmSession(
          cookie: _cookie,
          visitorData: 'visitor',
          authUser: '2',
          dataSyncId: 'page||user',
        ),
        now: () => DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000),
      );
      final headers = client.headers();
      expect(headers['Cookie'], _cookie);
      expect(
        headers['Authorization'],
        'SAPISIDHASH 1700000000_a7ca805bfb7d44212f4eb3f5e51d74ed968bb718',
      );
      expect(headers['X-Goog-AuthUser'], '2');
      expect(headers['X-Goog-Visitor-Id'], 'visitor');
      expect(headers['X-Goog-PageId'], 'page');
      expect(client.context()['user'], containsPair('onBehalfOfUser', 'page'));
      expect(client.clientVersion, YtmClient.fallbackClientVersion);
      expect(headers['X-Goog-Api-Format-Version'], '1');
    });

    test('the stats URL must be a YouTube stats endpoint', () {
      expect(playbackStatsBaseUrl(_playerAnswer()), isNotNull);
      expect(
        playbackStatsBaseUrl(
          _playerAnswer(url: 'https://evil.example/api/stats/playback'),
        ),
        isNull,
      );
      expect(
        playbackStatsBaseUrl(
          _playerAnswer(url: 'http://s.youtube.com/api/stats/playback'),
        ),
        isNull,
      );
      expect(playbackStatsBaseUrl(const {}), isNull);
    });

    test('the history ping adds the web player parameters', () {
      final url = historyPingUrl(
        playbackStatsBaseUrl(_playerAnswer())!,
        cpn: 'ABCDEFGHIJKLMNOP',
      );
      expect(url.queryParameters, containsPair('ver', '2'));
      expect(url.queryParameters, containsPair('c', 'WEB_REMIX'));
      expect(url.queryParameters, containsPair('cpn', 'ABCDEFGHIJKLMNOP'));
      expect(url.queryParameters, containsPair('docid', 'x'));
    });

    test('addToHistory asks the player signed in, then pings', () async {
      final requests = <http.Request>[];
      final client = YtmClient(
        _session,
        httpClient: MockClient((request) async {
          requests.add(request);
          if (request.url.path == '/youtubei/v1/player') {
            return http.Response(jsonEncode(_playerAnswer()), 200);
          }
          return http.Response('', 204);
        }),
      );
      await client.addToHistory('dQw4w9WgXcQ');
      expect(requests, hasLength(2));
      final body = jsonDecode(requests[0].body);
      expect(body['videoId'], 'dQw4w9WgXcQ');
      expect(
        body['playbackContext']['contentPlaybackContext']['signatureTimestamp'],
        isA<int>(),
      );
      expect(requests[1].method, 'GET');
      expect(requests[1].url.host, 's.youtube.com');
      expect(requests[1].headers['Cookie'], _cookie);
    });

    test('a signed-out player answer is an auth failure, not a ping', () async {
      var pinged = false;
      final client = YtmClient(
        _session,
        httpClient: MockClient((request) async {
          if (request.url.path == '/youtubei/v1/player') {
            return http.Response(
              jsonEncode(_playerAnswer(loggedIn: false)),
              200,
            );
          }
          pinged = true;
          return http.Response('', 204);
        }),
      );
      await expectLater(
        client.addToHistory('dQw4w9WgXcQ'),
        throwsA(isA<YtmAuthException>()),
      );
      expect(pinged, isFalse);
    });

    test('statuses map to retry, auth and permanent failures', () async {
      Future<void> withStatus(int status) => YtmClient(
        _session,
        httpClient: MockClient((_) async => http.Response('{}', status)),
      ).accountInfo();
      await expectLater(withStatus(401), throwsA(isA<YtmAuthException>()));
      await expectLater(withStatus(503), throwsA(isA<YtmTransientException>()));
      await expectLater(withStatus(429), throwsA(isA<YtmTransientException>()));
      await expectLater(withStatus(400), throwsA(isA<YtmPermanentException>()));
    });

    test('account info is read from the account menu', () async {
      final client = YtmClient(
        _session,
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'actions': [
                {
                  'openPopupAction': {
                    'popup': {
                      'multiPageMenuRenderer': {
                        'header': {
                          'activeAccountHeaderRenderer': {
                            'accountName': {
                              'runs': [
                                {'text': 'Jane'},
                              ],
                            },
                            'email': {'simpleText': 'jane@example.com'},
                          },
                        },
                      },
                    },
                  },
                },
              ],
            }),
            200,
          ),
        ),
      );
      final info = await client.accountInfo();
      expect(info.name, 'Jane');
      expect(info.email, 'jane@example.com');

      final signedOut = YtmClient(
        _session,
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      await expectLater(
        signedOut.accountInfo(),
        throwsA(isA<YtmAuthException>()),
      );
    });
  });

  group('threshold', () {
    test('30 s, or half of a shorter song', () {
      expect(
        PlayThreshold.thirtySeconds.requiredFor(const Duration(minutes: 3)),
        const Duration(seconds: 30),
      );
      expect(
        PlayThreshold.thirtySeconds.requiredFor(const Duration(seconds: 40)),
        const Duration(seconds: 20),
      );
      expect(
        PlayThreshold.thirtySeconds.requiredFor(null),
        const Duration(seconds: 30),
      );
      expect(
        PlayThreshold.half.requiredFor(const Duration(minutes: 4)),
        const Duration(minutes: 2),
      );
      expect(PlayThreshold.start.requiredFor(null), const Duration(seconds: 5));
      expect(PlayThreshold.fromName('bogus'), PlayThreshold.thirtySeconds);
    });
  });

  group('tracker', () {
    late DateTime now;
    late List<String> played;
    late PlayThresholdTracker tracker;

    void advance(int seconds) => now = now.add(Duration(seconds: seconds));

    setUp(() {
      now = DateTime(2026, 12, 8, 12);
      played = [];
      tracker = PlayThresholdTracker(
        onPlayed: played.add,
        threshold: () => PlayThreshold.thirtySeconds,
        now: () => now,
      );
    });

    test('paused time does not count, and a play is reported once', () {
      tracker
        ..onSong('dQw4w9WgXcQ', duration: const Duration(minutes: 3))
        ..onPlaying(true);
      advance(20);
      tracker.onPlaying(false);
      advance(600);
      tracker.check();
      expect(played, isEmpty);
      tracker.onPlaying(true);
      advance(10);
      tracker.check();
      expect(played, ['dQw4w9WgXcQ']);
      advance(60);
      tracker.check();
      expect(played, hasLength(1));
    });

    test('skipping before the threshold reports nothing', () {
      tracker
        ..onSong('dQw4w9WgXcQ')
        ..onPlaying(true);
      advance(10);
      tracker.onSong('9bZkp7q19f0');
      advance(30);
      tracker.check();
      expect(played, ['9bZkp7q19f0']);
    });

    test('a replay of the same song is a new play', () {
      tracker
        ..onSong('dQw4w9WgXcQ')
        ..onPlaying(true);
      advance(40);
      tracker
        ..onPosition(const Duration(seconds: 40))
        ..check()
        ..onPosition(Duration.zero);
      advance(40);
      tracker.check();
      expect(played, ['dQw4w9WgXcQ', 'dQw4w9WgXcQ']);
    });

    test('a duration update keeps the current play', () {
      tracker
        ..onSong('dQw4w9WgXcQ')
        ..onPlaying(true);
      advance(25);
      tracker
        ..onSong('dQw4w9WgXcQ', duration: const Duration(seconds: 40))
        ..check();
      expect(played, ['dQw4w9WgXcQ']);
    });

    test('ineligible songs are never reported', () {
      tracker
        ..onSong('dQw4w9WgXcQ', eligible: false)
        ..onPlaying(true);
      advance(300);
      tracker.check();
      expect(played, isEmpty);
    });
  });

  group('history service', () {
    late _MemoryQueue queue;
    late YtmAccountService account;
    late ValueNotifier<bool> enabled;
    late ValueNotifier<bool> offline;
    late List<http.Request> requests;
    late http.Response Function(http.Request) respond;
    late YtmHistoryService service;
    var now = DateTime(2026, 12, 8, 12);

    setUp(() {
      queue = _MemoryQueue();
      requests = [];
      respond = (request) => request.url.path == '/youtubei/v1/player'
          ? http.Response(jsonEncode(_playerAnswer()), 200)
          : http.Response('', 204);
      account = YtmAccountService(
        store: _MemoryStore(),
        clientFactory: (session) => YtmClient(
          session,
          httpClient: MockClient((request) async {
            requests.add(request);
            return respond(request);
          }),
        ),
      )..debugSetSession(_session);
      enabled = ValueNotifier(true);
      offline = ValueNotifier(false);
      now = DateTime(2026, 12, 8, 12);
      service = YtmHistoryService(
        account: account,
        store: queue,
        now: () => now,
        enabled: enabled,
        threshold: ValueNotifier('thirtySeconds'),
        offline: offline,
      );
    });

    tearDown(() => service.dispose());

    int pings() => requests.where((r) => r.method == 'GET').length;

    test('a play is sent and leaves the queue', () async {
      service.recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(pings(), 1);
      expect(service.debugQueue, isEmpty);
      expect(queue.saved, isEmpty);
      expect(service.lastSentAt.value, now);
    });

    test('nothing is queued when turned off or signed out', () async {
      enabled.value = false;
      service.recordPlay('dQw4w9WgXcQ');
      enabled.value = true;
      account.debugSetSession(null);
      service.recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(service.debugQueue, isEmpty);
      expect(requests, isEmpty);
    });

    test('a network failure keeps the play and schedules a retry', () async {
      respond = (_) => throw http.ClientException('offline');
      service.recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(service.debugQueue.single.attempts, 1);
      expect(queue.saved, hasLength(1));
      expect(service.debugRetryScheduled, isTrue);

      respond = (request) => request.url.path == '/youtubei/v1/player'
          ? http.Response(jsonEncode(_playerAnswer()), 200)
          : http.Response('', 204);
      await service.flush();
      expect(service.debugQueue, isEmpty);
    });

    test('offline mode holds plays until it ends', () async {
      offline.value = true;
      service.recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(requests, isEmpty);
      expect(service.debugQueue, hasLength(1));
      offline.value = false;
      await service.flush();
      expect(service.debugQueue, isEmpty);
    });

    test('a rejected session stops sending and keeps the plays', () async {
      respond = (_) => http.Response('', 401);
      service
        ..recordPlay('dQw4w9WgXcQ')
        ..recordPlay('9bZkp7q19f0');
      await service.flush();
      expect(account.status.value, YtmAccountStatus.expired);
      expect(service.debugQueue, hasLength(2));

      // Still recorded while expired, sent after signing in again.
      service.recordPlay('kJQP7kiw5Fk');
      expect(service.debugQueue, hasLength(3));
      respond = (request) => request.url.path == '/youtubei/v1/player'
          ? http.Response(jsonEncode(_playerAnswer()), 200)
          : http.Response('', 204);
      account.debugSetSession(_session);
      await service.flush();
      expect(service.debugQueue, isEmpty);
    });

    test('a video YouTube refuses is dropped, the rest still go', () async {
      respond = (request) {
        if (request.url.path != '/youtubei/v1/player') {
          return http.Response('', 204);
        }
        final id = jsonDecode(request.body)['videoId'];
        return id == 'aaaaaaaaaaa'
            ? http.Response(jsonEncode({'playabilityStatus': {}}), 200)
            : http.Response(jsonEncode(_playerAnswer()), 200);
      };
      service
        ..recordPlay('aaaaaaaaaaa')
        ..recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(service.debugQueue, isEmpty);
      expect(pings(), 1);
    });

    test('signing out discards the queue', () async {
      respond = (_) => throw http.ClientException('offline');
      service
        ..attach(
          mediaItems: const Stream<MediaItem?>.empty(),
          playerStates: const Stream.empty(),
          positions: const Stream.empty(),
        )
        ..recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(service.debugQueue, hasLength(1));
      account.debugSetSession(null);
      await Future<void>.delayed(Duration.zero);
      expect(service.debugQueue, isEmpty);
      expect(queue.saved, isEmpty);
    });

    test('a refreshed cookie is stored for the next requests', () async {
      final store = _MemoryStore();
      account = YtmAccountService(
        store: store,
        clientFactory: (session) => YtmClient(
          session,
          httpClient: MockClient((request) async {
            requests.add(request);
            return request.url.path == '/youtubei/v1/player'
                ? http.Response(
                    jsonEncode(_playerAnswer()),
                    200,
                    headers: {'set-cookie': 'SID=fresh; Path=/'},
                  )
                : http.Response('', 204);
          }),
        ),
      )..debugSetSession(_session);
      service = YtmHistoryService(
        account: account,
        store: queue,
        now: () => now,
        enabled: enabled,
        threshold: ValueNotifier('thirtySeconds'),
        offline: offline,
      )..recordPlay('dQw4w9WgXcQ');
      await service.flush();
      expect(requests.last.headers['Cookie'], contains('SID=fresh'));
      expect(account.session.value!.cookie, contains('SID=fresh'));
      expect(YtmSession.decode(store.value)!.cookie, contains('SID=fresh'));
    });

    test('the queue is capped and old plays expire', () async {
      offline.value = true;
      for (var i = 0; i < YtmHistoryService.maxPending + 5; i++) {
        service.recordPlay('dQw4w9WgXcQ');
      }
      expect(service.debugQueue, hasLength(YtmHistoryService.maxPending));

      now = now.add(YtmHistoryService.maxAge + const Duration(hours: 1));
      offline.value = false;
      await service.flush();
      expect(requests, isEmpty);
      expect(service.debugQueue, isEmpty);
    });

    test('plays survive a restart', () async {
      offline.value = true;
      service.recordPlay('dQw4w9WgXcQ');
      await Future<void>.delayed(Duration.zero);
      final restarted = YtmHistoryService(
        account: account,
        store: queue,
        now: () => now,
        enabled: enabled,
        threshold: ValueNotifier('thirtySeconds'),
        offline: ValueNotifier(false),
      );
      await restarted.flush();
      expect(pings(), 1);
      expect(queue.saved, isEmpty);
    });

    test('retry delays double up to 30 minutes', () {
      expect(YtmHistoryService.retryDelay(1), const Duration(seconds: 30));
      expect(YtmHistoryService.retryDelay(2), const Duration(minutes: 1));
      expect(YtmHistoryService.retryDelay(20), const Duration(minutes: 30));
    });
  });

  group('account service', () {
    test('sign-in checks the account before storing the session', () async {
      final store = _MemoryStore();
      final account = YtmAccountService(
        store: store,
        clientFactory: (session) => YtmClient(
          session,
          httpClient: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'activeAccountHeaderRenderer': {
                  'accountName': {'simpleText': 'Jane'},
                },
              }),
              200,
            ),
          ),
        ),
      );
      final session = await account.completeSignIn(
        cookie: _cookie,
        visitorData: 'visitor',
        sessionIndex: '1',
      );
      expect(session.accountName, 'Jane');
      expect(session.authUser, '1');
      expect(account.status.value, YtmAccountStatus.signedIn);
      expect(YtmSession.decode(store.value)?.accountName, 'Jane');
    });

    test('a sign-in YouTube does not recognise stores nothing', () async {
      final store = _MemoryStore();
      final account = YtmAccountService(
        store: store,
        clientFactory: (session) => YtmClient(
          session,
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
      );
      await expectLater(
        account.completeSignIn(cookie: _cookie, visitorData: 'v'),
        throwsA(isA<YtmAuthException>()),
      );
      expect(store.value, isNull);
      expect(account.status.value, YtmAccountStatus.signedOut);
    });
  });
}
