import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import 'analytics_service.dart';
import 'file_naming_service.dart';
import 'local_storage_service.dart';

/// Sends what the phone knows about the parcels saved before 2026-12-26 to the
/// tracker in the cloud, once.
///
/// Since then every save and edit sends the details of its parcel by itself
/// ([LocalStorageService.writeMetaJson]). Until then remarks, video length and
/// photo times were on the phone only.
class ParcelBackfill {
  ParcelBackfill._();

  static const _sentUpToKey = 'parcels_sent_up_to';
  static const _all = '~'; // sorts behind every folder name

  static const batchSize = 100;

  /// Sends the next [batchSize] parcels, in the order of their folder names.
  /// True when there are more.
  ///
  /// Completes when they have arrived, without a network not before it is back.
  /// An app that is closed meanwhile starts with the same ones again, so a
  /// parcel may arrive twice; the later one counts.
  static Future<bool> sendNext() async {
    if (AppConfig.isDemo || !AnalyticsService.isOn) return false;
    final prefs = await SharedPreferences.getInstance();
    final sentUpTo = prefs.getString(_sentUpToKey) ?? '';
    if (sentUpTo == _all) return false;

    final storage = LocalStorageService();
    final left = [
      for (final key in await storage.listOrderKeys())
        if (key.compareTo(sentUpTo) > 0 && FileNamingService.modeFromFolder(key) != null) key,
    ]..sort();
    // Nothing at all can also mean that the folder cannot be read yet.
    if (left.isEmpty) return false;

    final batch = left.take(batchSize).toList();
    final records = await storage.parcelRecords(batch);
    final arrived = await Future.wait([
      for (final MapEntry(:key, value: details) in records.entries)
        AnalyticsService.record(
          event: 'parcel_record',
          mode: FileNamingService.modeFromFolder(key)!.name,
          orderId: FileNamingService.bareOrderIdFromFolder(key),
          awb: _text(details['awb']),
          qc: _text(details['verdict']),
          qcSub: switch (details['qc_sub_reasons']) {
            final List<Object?> reasons => reasons.join('+'),
            _ => null,
          },
          details: details,
        ),
    ]);
    if (!arrived.contains(true)) return false; // refused altogether: next start

    final more = left.length > batch.length;
    await prefs.setString(_sentUpToKey, more ? batch.last : _all);
    return more;
  }

  static String? _text(Object? value) => value is String ? value : null;
}
