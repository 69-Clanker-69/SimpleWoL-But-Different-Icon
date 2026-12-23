import 'dart:convert';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'dart:io';
import 'data.dart';

class DeviceStorage {
  static const _fileName = 'devices.json';

  /// Optional override for the directory that holds devices.json.
  /// Used by tests to point the storage at a temporary directory.
  /// When null, the app documents directory is used.
  static String? documentsDirectoryOverride;

  Future<String> getFilePath() async {
    final directory =
        documentsDirectoryOverride ??
        (await getApplicationDocumentsDirectory()).path;
    return '$directory/$_fileName';
  }

  /// Errors from the most recent loadDevices call, shown in the UI.
  List<String> lastLoadErrors = [];

  /// Optional override for loading the raw device list. Used by tests to
  /// hold the load on a Completer instead of doing real file I/O. When null,
  /// [loadDevices] reads devices.json as usual.
  static Future<List<StorageDevice>> Function()? loadDevicesOverride;

  /// Loads the devices from the storage file.
  ///
  /// A missing file means an empty list. If the file exists but cannot be
  /// parsed (bad JSON, wrong field types, wrong date format), the damaged
  /// file is copied to a timestamped backup that is never overwritten, so
  /// the original data survives, and the error is reported through
  /// [lastLoadErrors].
  Future<List<StorageDevice>> loadDevices() async {
    lastLoadErrors = [];
    if (loadDevicesOverride != null) {
      return loadDevicesOverride!();
    }
    try {
      final filePath = await getFilePath();
      final file = File(filePath);
      final fileContents = await file.readAsString();
      final jsonData = json.decode(fileContents) as List<dynamic>;
      return jsonData.map((item) => StorageDevice.fromJson(item)).toList();
    } on FileSystemException {
      // no file yet: that is a normal empty state, not an error
      return [];
    } on FormatException catch (e) {
      await _backupDamagedFile('format', e.message);
      return [];
    } on TypeError catch (e) {
      await _backupDamagedFile('type', e.toString());
      return [];
    }
  }

  /// Copies the damaged storage file to a timestamped backup next to it.
  /// The backup name includes the current time, so it is never overwritten.
  Future<void> _backupDamagedFile(String reason, String message) async {
    try {
      final filePath = await getFilePath();
      final file = File(filePath);
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
      final backupPath = '$filePath.$stamp.bak';
      await file.copy(backupPath);
      lastLoadErrors.add(
        'Devices file was damaged ($reason: $message). A backup was saved to $backupPath',
      );
    } on FileSystemException {
      lastLoadErrors.add('Devices file was damaged and could not be backed up');
    }
  }

  /// Saves a list of devices to the file [_fileName] in the app documents directory.
  ///
  /// Writes to a temporary file first and flushes it to disk, then renames
  /// it over the real file. Rename is atomic on the same filesystem, so a
  /// crash during the write can never leave a half-written devices.json.
  /// [devices] the list of devices to save
  Future<void> saveDevices(List<StorageDevice> devices) async {
    final filePath = await getFilePath();
    final jsonData = devices.map((item) => item.toJson()).toList();
    final jsonString = json.encode(jsonData);
    final tempFile = File('$filePath.tmp');
    await tempFile.writeAsString(jsonString, flush: true);
    await tempFile.rename(filePath);
  }

  /// Adds a new device to the list of devices
  /// [device] the device to add
  Future<(List<StorageDevice>, StorageDevice)> addDevice(
    NetworkDevice device,
    List<StorageDevice> devices,
  ) async {
    final storageDevice = device.toStorageDevice(
      id: const Uuid().v1(),
      modified: DateTime.now(),
    );
    final updatedDevices = [...devices, storageDevice];
    await saveDevices(updatedDevices);
    return (updatedDevices, storageDevice);
  }

  /// Updates a device in the list of devices
  /// [updatedDevice] the device to update
  /// [devices] the list of all devices
  Future<(List<StorageDevice>, StorageDevice)> updateDevice(
    StorageDevice updatedDevice,
    List<StorageDevice> devices,
  ) async {
    final updatedDevices = devices.map((device) {
      if (device.id == updatedDevice.id) {
        return updatedDevice.copyWith(modified: DateTime.now());
      }
      return device;
    }).toList();
    await saveDevices(updatedDevices);
    return (updatedDevices, updatedDevice);
  }

  /// Deletes a device from the list of devices
  /// [deviceId] the id of the device to delete
  Future<List<StorageDevice>> deleteDevice(
    String deviceId,
    List<StorageDevice> devices,
  ) async {
    final updatedDevices = devices
        .where((device) => device.id != deviceId)
        .toList();
    await saveDevices(updatedDevices);
    return updatedDevices;
  }

  /// Deletes the devices file
  Future<void> deleteAllDevices() async {
    try {
      final filePath = await getFilePath();
      final file = File(filePath);
      await file.delete();
    } on FileSystemException {
      // ignore
    }
  }
}
