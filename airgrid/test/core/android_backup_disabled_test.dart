import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Android backs up app data by default. The privacy policy promises messages
/// stay on the device, so losing either of these settings breaks that promise
/// without any visible symptom.
void main() {
  test('manifest turns Android backup off', () {
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();

    expect(manifest, contains('android:allowBackup="false"'));
    expect(
      manifest,
      contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
    );
  });

  test('extraction rules exclude all data from cloud and device transfer', () {
    final rules = File(
      'android/app/src/main/res/xml/data_extraction_rules.xml',
    ).readAsStringSync();

    for (final section in ['cloud-backup', 'device-transfer']) {
      final body = RegExp(
        '<$section>(.*?)</$section>',
        dotAll: true,
      ).firstMatch(rules)?.group(1);
      expect(body, isNotNull, reason: '$section section is missing');
      expect(body, isNot(contains('<include')));
      for (final domain in [
        'root',
        'file',
        'database',
        'sharedpref',
        'external',
      ]) {
        expect(body, contains('<exclude domain="$domain" path="." />'));
      }
    }
  });
}
