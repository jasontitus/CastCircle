import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:castcircle/data/services/tts_service.dart';
import 'package:castcircle/data/services/kokoro_onnx_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TtsService', () {
    test('is a singleton', () {
      expect(identical(TtsService.instance, TtsService.instance), true);
    });

    test('defaults to system engine when Kokoro is unavailable', () async {
      const kokoroChannel = MethodChannel('com.lineguide/kokoro_mlx');
      const flutterTtsChannel = MethodChannel('flutter_tts');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      messenger.setMockMethodCallHandler(kokoroChannel, (call) async {
        if (call.method == 'getModelStatus') {
          return <String, dynamic>{'downloaded': false, 'loaded': false};
        }
        if (call.method == 'loadModel') return false;
        return null;
      });
      messenger.setMockMethodCallHandler(flutterTtsChannel, (call) async {
        if (call.method == 'getVoices') return <dynamic>[];
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(kokoroChannel, null);
        messenger.setMockMethodCallHandler(flutterTtsChannel, null);
      });

      final service = TtsService.instance;
      await service.init();

      expect(service.isKokoroLoaded, isFalse);
      expect(service.activeEngine, TtsEngine.system);
    });

    group('system voices', () {
      const channel = MethodChannel('flutter_tts');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final tts = TtsService.instance;

      Map<String, String> voice(
        String name,
        String locale, {
        String? network,
        String features = '',
      }) => {
        'name': name,
        'locale': locale,
        'network_required': ?network,
        'features': features,
      };

      /// The names of the voices that speak when the phone offers [voices].
      Future<Set<String?>> spokenBy(
        List<Map<String, String>> voices, {
        String locale = 'en-GB',
        bool assigned = true,
      }) async {
        final used = <String?>{};
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getVoices') return voices;
          if (call.method == 'setVoice') {
            used.add((call.arguments as Map)['name'] as String?);
          }
          return 1;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tts.init();
        await tts.setLocale(locale);
        for (var i = 0; i < 8; i++) {
          final name = assigned ? 'ROLE $i' : 'NOBODY $i';
          if (assigned) {
            tts.assignVoice(name, i, locale: locale, isMale: i.isEven);
          }
          await tts.speak('Who is there?', character: name);
          await tts.stop();
        }
        return used;
      }

      test(
        'one that needs the network is not used beside a local one',
        () async {
          final voices = [
            voice('en-gb-x-gba-network', 'en-GB', network: '1'),
            voice('en-gb-x-gbb-network', 'en-GB', network: '1'),
            voice('en-gb-x-gba-local', 'en-GB', network: '0'),
            voice('plain-name', 'en-GB', network: '1'),
            voice('de-de-x-dea-local', 'de-DE', network: '0'),
          ];
          expect(await spokenBy(voices), {'en-gb-x-gba-local'});
          expect(await spokenBy(voices, assigned: false), {
            'en-gb-x-gba-local',
          });
        },
      );

      test('nor when only its name tells', () async {
        expect(
          await spokenBy([
            voice('en-gb-x-gba-network', 'en-GB'),
            voice('en-gb-x-gba-local', 'en-GB'),
          ]),
          {'en-gb-x-gba-local'},
        );
      });

      test('speaks at the speed of the character and the rehearsal', () async {
        final rates = <Object?>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getVoices') return <dynamic>[];
          if (call.method == 'setSpeechRate') rates.add(call.arguments);
          return 1;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tts.init();
        Future<Object?> rateAt(double speed) async {
          rates.clear();
          tts.setPlaybackSpeed('GHOST', speed);
          await tts.speak('Mark me.', character: 'GHOST');
          await tts.stop();
          return rates.lastOrNull;
        }

        tts.assignVoice('GHOST', 0, speed: 0.8);
        // The normal rate of the plugin is 0.5, and its highest 1.
        expect(await rateAt(1), closeTo(0.4, 0.001));
        expect(await rateAt(1.5), closeTo(0.6, 0.001));
        expect(await rateAt(3), 1);
      });

      test('a local voice with another accent comes first', () async {
        expect(
          await spokenBy([
            voice('en-gb-x-gba-network', 'en-GB', network: '1'),
            voice('en-us-x-iob-local', 'en-US', network: '0'),
          ]),
          {'en-us-x-iob-local'},
        );
      });

      test('a voice still to be downloaded comes after a local one', () async {
        const missing = 'networkTimeoutMs\tnotInstalled';
        final notInstalled = voice(
          'en-gb-x-gba-local',
          'en-GB',
          network: '0',
          features: missing,
        );
        expect(
          await spokenBy([
            notInstalled,
            voice('en-gb-x-gbb-local', 'en-GB', network: '0'),
          ]),
          {'en-gb-x-gbb-local'},
        );
        expect(
          await spokenBy([
            voice('en-gb-x-gbb-network', 'en-GB', network: '1'),
            notInstalled,
          ]),
          {'en-gb-x-gba-local'},
        );
      });

      test(
        'with nothing else for the language the network one speaks',
        () async {
          expect(
            await spokenBy([
              voice('en-gb-x-gba-network', 'en-GB', network: '1'),
              voice('de-de-x-dea-local', 'de-DE', network: '0'),
            ]),
            {'en-gb-x-gba-network'},
          );
        },
      );

      test('phones without network voices keep their own default', () async {
        expect(
          await spokenBy([voice('Daniel', 'en-GB')], assigned: false),
          isEmpty,
        );
      });
    });

    test('TtsEngine enum has expected values', () {
      expect(
        TtsEngine.values,
        containsAll([
          TtsEngine.kokoroMlx,
          TtsEngine.kokoroOnnx,
          TtsEngine.system,
        ]),
      );
      expect(TtsEngine.values.length, 3);
    });

    test('registered voice IDs map exactly and unknown IDs are rejected', () {
      for (final entry in KokoroOnnxService.voiceIds.entries) {
        expect(KokoroOnnxService.speakerIdForVoice(entry.key), entry.value);
        expect(
          TtsService.instance.assignVoice(
            'known-${entry.key}',
            entry.value,
            voiceId: entry.key,
          ),
          isTrue,
        );
      }

      expect(KokoroOnnxService.speakerIdForVoice('unknown_voice'), isNull);
      expect(
        TtsService.instance.assignVoice(
          'bad-override',
          0,
          voiceId: 'unknown_voice',
        ),
        isFalse,
      );
    });
  });

  group('TtsService.expandAbbreviations', () {
    test('expands the title abbreviations that pepper period scripts', () {
      expect(
        TtsService.expandAbbreviations(
          'Mr. Darcy and Mrs. Bennet met Dr. Long',
        ),
        'Mister Darcy and Missus Bennet met Doctor Long',
      );
    });

    test('removes the false sentence boundary inside a line', () {
      // The period after "Mr" must be GONE so neither our splitter nor
      // Kokoro's internal one pauses after it.
      final out = TtsService.expandAbbreviations(
        'Your Mr. Darcy is so high and conceited.',
      );
      expect(out.contains('Mr.'), false);
      expect(out, 'Your Mister Darcy is so high and conceited.');
    });

    test('leaves ordinary words containing the letters alone', () {
      expect(
        TtsService.expandAbbreviations('Milk St is a street'),
        'Milk St is a street',
      ); // no period → untouched
      expect(
        TtsService.expandAbbreviations('The mist rolled in.'),
        'The mist rolled in.',
      );
      expect(
        TtsService.expandAbbreviations('He grimaced. Mrs. Hill smiled.'),
        'He grimaced. Missus Hill smiled.',
      );
    });

    test('does not touch lowercase or sentence-final ordinary periods', () {
      expect(
        TtsService.expandAbbreviations('I will visit the dr. tomorrow'),
        'I will visit the dr. tomorrow',
      ); // lowercase → left alone
    });
  });

  group('TtsService.stripStageDirections', () {
    test('removes a closed parenthetical', () {
      expect(
        TtsService.stripStageDirections('(crossing) Hello there.'),
        'Hello there.',
      );
      expect(
        TtsService.stripStageDirections('Hello (softly) world'),
        'Hello world',
      );
    });

    test('removes bracketed directions', () {
      expect(
        TtsService.stripStageDirections('[aside] He is a fool.'),
        'He is a fool.',
      );
    });

    test('removes an UNCLOSED direction running to end of line (OCR case)', () {
      // OCR'd scripts drop the closing ')'; everything from '(' to EOL is the
      // stage direction.
      expect(
        TtsService.stripStageDirections(
          'Nothing would delight me more. (MRS. GARDINER and ELIZABETH turn to',
        ),
        'Nothing would delight me more.',
      );
    });

    test('leaves plain dialogue untouched', () {
      expect(
        TtsService.stripStageDirections('Nothing would delight me more.'),
        'Nothing would delight me more.',
      );
    });

    test('a line that is entirely a direction collapses to empty', () {
      expect(TtsService.stripStageDirections('(she exits)'), '');
    });
  });
}
