import 'dart:async';
import 'package:flutter/material.dart';
import 'package:simple_wake_on_lan/gen/l10n/app_localizations.dart';
import 'package:simple_wake_on_lan/constants.dart';
import 'bottom_sheet_form.dart';
import '../../services/data.dart';
import '../../services/network.dart';
import '../../widgets/layout_elements.dart';
import '../../widgets/universal_ui_components.dart';

class DiscoverPage extends StatefulWidget {
  final Function(List<StorageDevice>, String?) updateDevicesList;
  final List<StorageDevice> devices;

  const DiscoverPage(
      {super.key, required this.updateDevicesList, required this.devices});

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  @override
  void initState() {
    super.initState();
    // No fire-and-forget calls here: _deviceDiscovery awaits initSubnet
    // itself and shows the "no network" state when there is no Wi-Fi IP.
    _startDiscovery();
  }

  bool _scanning = false;

  // Returns true when a scan actually ran, false when one was already
  // running and this call was skipped.
  Future<bool> _startDiscovery() async {
    // Pull-to-refresh and initState can overlap; never scan twice.
    if (_scanning) return false;
    _scanning = true;
    try {
      await _deviceDiscovery();
      return true;
    } finally {
      _scanning = false;
    }
  }

  String? _subnet;

  Future<String?> initSubnet() async {
    // Awaited by the caller instead of running fire-and-forget.
    final String? ip = await wifiIpLookup();
    final String? subnet = (ip != null && ip.lastIndexOf('.') > 0)
        ? ip.substring(0, ip.lastIndexOf('.'))
        : null;

    if (!mounted) return subnet;

    setState(() {
      _subnet = subnet;
    });
    return subnet;
  }

  // variables for discovering network devices and showing the progress in the ui
  StreamSubscription<NetworkDevice>? _subscription;
  final List<NetworkDevice> _devices = [];
  double _progress = 0.0;

  // method to discover devices on the network
  Future<void> _deviceDiscovery() async {
    setState(() {
      _devices.clear();
      _progress = 0.0;
    });

    // Get the subnet by awaiting it. Without a Wi-Fi IP there is nothing to
    // scan: the "no network found" card stays visible and we simply stop
    // instead of looping forever. Pull-to-refresh calls this again, so
    // retrying works once Wi-Fi is back.
    final subnet = await initSubnet();
    if (subnet == null) return;
    if (!mounted) return;

    // scanStream wraps the scan so its future completes when the stream
    // closes; awaiting it in onRefresh tells us the scan is really done.
    final completer = Completer<void>();
    final stream = scanStream(findDevicesInNetwork(subnet, (progress) {
      if (!mounted) {
        // Exit the loop if the widget is no longer mounted.
        return;
      }
      setState(() {
        _progress = progress;
      });
    }));

    _subscription = stream.listen((device) {
      if (!mounted) {
        // Exit the loop if the widget is no longer mounted.
        _subscription = null;
        return;
      }
      setState(() {
        _devices.add(device);
        //_devices.sort();
        _devices.sort((NetworkDevice a, NetworkDevice b) => -a.compareTo(b));
      });
    }, onDone: () {
      if (mounted) {
        setState(() {
          _subscription = null;
        });
      }
      if (!completer.isCompleted) completer.complete();
    });
    // If the screen is gone the stream may never close: do not hang the
    // refresh indicator forever.
    completer.future.timeout(const Duration(seconds: 60), onTimeout: () { /* ignore */ });
    return completer.future;
  }

  @override
  void dispose() {
    super.dispose();
    _subscription?.cancel();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(AppLocalizations.of(context)!.discoverTitle),
      ),
      floatingActionButton: ActionButton(
          onPressed: () => showCustomBottomSheet(
              context: context,
              formPage: NetworkDeviceFormPage(
                  title:
                      AppLocalizations.of(context)!.discoverAddDeviceAlertTitle,
                  device: NetworkDevice(),
                  devices: widget.devices,
                  onSubmitDeviceCallback: widget.updateDevicesList)),
          text: AppLocalizations.of(context)!.discoverAddCustomDeviceButton,
          icon: const Icon(Icons.add)),
      body: buildListview(),
      // This trailing comma makes auto-formatting nicer for build methods.
    );
  }

  Widget buildListview() {
    return RefreshIndicator(
      // on refresh call network method and update the list
      onRefresh: () async {
        // on refresh should just be called when a scan of the network is done;
        // it must also retry after a scan that found no network at all, and
        // when a refresh lands mid-scan it waits for that scan and then runs
        // a fresh one instead of silently doing nothing.
        bool ran = await _startDiscovery();
        if (!ran && mounted) {
          // a scan was already running: _startDiscovery returned false, so
          // wait for it to finish and start a fresh scan
          while (_subscription != null && mounted) {
            await Future.delayed(const Duration(milliseconds: 100));
          }
          if (mounted) await _startDiscovery();
        }
      },
      child: Column(
        children: [
          Visibility(
              visible: _subscription != null,
              child: LinearProgressIndicator(value: _progress)),
          Expanded(
            child: ListView(
              padding: AppConstants.screenPaddingScrollView,
              children: [
                TextTitle(
                  children: [
                    getSubnetInfo(),
                  ],
                ),
                TextTitle(
                  title:
                      AppLocalizations.of(context)!.discoverNetworkDevicesTitle,
                  children: [
                    Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (_devices.isNotEmpty)
                          ListView.builder(
                            physics: const NeverScrollableScrollPhysics(),
                            shrinkWrap: true,
                            itemCount: _devices.length,
                            itemBuilder: (context, index) {
                              String? title, subtitle;
                              if (_devices[index].hostName != "") {
                                title = _devices[index].hostName;
                                subtitle = _devices[index].ipAddress;
                              } else {
                                title = _devices[index].ipAddress;
                              }
                              return DeviceCard(
                                title: title,
                                subtitle: subtitle,
                                onTap: () => showCustomBottomSheet(
                                    context: context,
                                    formPage: NetworkDeviceFormPage(
                                        title: AppLocalizations.of(context)!
                                            .discoverAddDeviceAlertTitle,
                                        device: _devices[index]
                                            .copyWith(wolPort: 9),
                                        devices: widget.devices,
                                        onSubmitDeviceCallback:
                                            widget.updateDevicesList)),
                              );
                            },
                          ),
                        // if (_subscription == null)
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget getSubnetInfo() {
    String subnet =
        _subnet ?? AppLocalizations.of(context)!.discoverCardSubnetNoNetwork;
    return Card(
        elevation: 0,
        color:
            Theme.of(context).colorScheme.secondaryContainer, //primaryContainer
        child: InkWell(
            borderRadius: AppConstants.borderRadius,
            child: ListTile(
              title: Text(AppLocalizations.of(context)!.discoverCardTitle),
              subtitle: Text(
                  "${AppLocalizations.of(context)!.discoverCardSubnet} $subnet"),
              minLeadingWidth: 0,
              leading: const SizedBox(
                height: double.infinity,
                child: Icon(
                  Icons.wifi,
                ),
              ),
            )));
  }

  void showBottomSheet(
      {required String title, required NetworkDevice device, int? port}) {
    showModalBottomSheet<dynamic>(
      isScrollControlled: true,
      // only expand the bottom sheet to 85% of the screen height
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (context) => NetworkDeviceFormPage(
          title: title,
          device: device.copyWith(wolPort: port),
          devices: widget.devices,
          onSubmitDeviceCallback: widget.updateDevicesList),
    );
  }
}
