import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../controllers/model_controller.dart';
import '../core/constants.dart';
import '../core/server_endpoint.dart';
import '../core/ui.dart';
import '../services/hive_service.dart';
import '../services/runtimes/engines/tarkh_engine.dart';
import '../services/tarkh_discovery_service.dart';

/// Explicit configuration of a remote Tarkh server. Network discovery and
/// testing affect only this draft; credentials and the active engine change
/// only when the user saves or explicitly chooses Save & use.
class TarkhSettingsSection extends StatefulWidget {
  const TarkhSettingsSection({super.key});

  @override
  State<TarkhSettingsSection> createState() => _TarkhSettingsSectionState();
}

class _TarkhSettingsSectionState extends State<TarkhSettingsSection> {
  late final HiveService _hive;
  late final TextEditingController _url;
  late final TextEditingController _key;
  late final TextEditingController _model;
  String _endpoint = '';
  String? _working;
  String? _notice;
  String? _error;
  bool _showKey = false;
  List<String> _models = [];
  List<TarkhPeer> _peers = [];
  bool? _loaded;

  bool get _busy => _working != null;

  @override
  void initState() {
    super.initState();
    _hive = Get.find<HiveService>();
    _url = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyTarkhServerUrl) ?? '',
    );
    _key = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyTarkhServerKey) ?? '',
    );
    _model = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyTarkhModelId) ?? '',
    );
    _endpoint = _identity(_url.text);
  }

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  static String _identity(String raw) {
    try {
      return normalizeServerEndpoint(raw, stripOpenAiSuffix: true);
    } on FormatException {
      return raw.trim();
    }
  }

  void _editEndpoint(String value) {
    final endpoint = _identity(value);
    if (endpoint == _endpoint) return;
    setState(() {
      _endpoint = endpoint;
      // Changing servers must not reuse a secret or model from the old host.
      _key.clear();
      _model.clear();
      _models = [];
      _loaded = null;
      _notice = null;
      _error = null;
    });
  }

  String _requireEndpoint() {
    final result = normalizeServerEndpoint(_url.text, stripOpenAiSuffix: true);
    if (result.isEmpty) {
      throw const FormatException('Enter the Tarkh server URL.');
    }
    return result;
  }

  String _safeError(Object error) {
    var message = error.toString();
    if (_key.text.trim().isNotEmpty) {
      message = message.replaceAll(_key.text.trim(), '••••');
    }
    return message.length > 300 ? '${message.substring(0, 300)}…' : message;
  }

  Future<void> _perform(String label, Future<void> Function() action) async {
    if (_busy || !mounted) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _working = label;
      _notice = null;
      _error = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => _error = _safeError(e));
    } finally {
      if (mounted) setState(() => _working = null);
    }
  }

  Future<void> _test() => _perform('Testing…', () async {
        final endpoint = _requireEndpoint();
        final apiKey = _key.text.trim();
        final engine = TarkhEngine(baseUrl: endpoint, apiKey: apiKey);
        setState(() {
          _models = [];
          _loaded = false;
        });
        final names = (await engine.models()).toSet().toList()..sort();
        final status = await engine.checkAvailability();
        if (!mounted) return;
        setState(() {
          _models = names;
          _loaded = status.available;
          if (_model.text.trim().isEmpty && names.isNotEmpty) {
            _model.text = names.first;
          }
          _notice = status.available
              ? (names.isEmpty
                  ? 'Server responded but listed no model.'
                  : 'Connected · ${names.length} model(s) available')
              : null;
          if (!status.available) {
            _error = _safeError(status.reason ?? 'Server model is not ready.');
          }
        });
      });

  Future<void> _discover() => _perform('Searching…', () async {
        final peers = await TarkhDiscoveryService().scan();
        if (!mounted) return;
        setState(() {
          _peers = peers;
          _notice = peers.isEmpty
              ? 'No Tarkh server found. Enter the address manually.'
              : 'Choose a server address below. Test it before saving.';
        });
      });

  Future<void> _save({required bool activate}) => _perform('Saving…', () async {
        final endpoint = activate
            ? _requireEndpoint()
            : normalizeServerEndpoint(_url.text, stripOpenAiSuffix: true);
        final key = _key.text.trim();
        final model = _model.text.trim();
        if (endpoint.isEmpty && (key.isNotEmpty || model.isNotEmpty)) {
          throw const FormatException(
            'Set the server URL before its key or model.',
          );
        }
        if (activate) {
          if (model.isEmpty) {
            throw const FormatException('Choose or enter a model ID.');
          }
          if (_loaded == false ||
              (_models.isNotEmpty && !_models.contains(model))) {
            throw StateError(
                'Test a ready server and choose a model it offers.');
          }
          await Get.find<ModelController>().activateTarkhRemoteModel(
            modelId: model,
            baseUrl: endpoint,
            apiKey: key,
          );
        } else {
          final oldEndpoint =
              _hive.getSetting<String>(AppConstants.keyTarkhServerUrl) ?? '';
          final oldKey =
              _hive.getSetting<String>(AppConstants.keyTarkhServerKey) ?? '';
          final oldModel =
              _hive.getSetting<String>(AppConstants.keyTarkhModelId) ?? '';
          await _hive.settingsBox.putAll({
            AppConstants.keyTarkhServerUrl: endpoint,
            AppConstants.keyTarkhServerKey: key,
            AppConstants.keyTarkhModelId: model,
          });
          if (endpoint != oldEndpoint || key != oldKey || model != oldModel) {
            if (TarkhEngine.localServerUrl.value.isEmpty) {
              TarkhEngine.loadedModelName.value = '';
            }
            TarkhEngine.settingsRevision.value++;
          }
        }
        if (!mounted) return;
        _url.text = endpoint;
        _endpoint = endpoint;
        showToast(
          'Saved',
          activate ? 'Tarkh selected for chat' : 'Tarkh server settings saved',
          tone: ToastTone.success,
        );
        setState(
          () => _notice = activate
              ? 'Selected for chat. Return to your conversation.'
              : 'Server settings saved.',
        );
      });

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final current = _model.text.trim();
    final knownModel = _models.contains(current);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppNotice(
          'Run Tarkh on a computer or phone and use its models from this device. '
          'Chat messages go to the server you select.',
          icon: Icons.hub_outlined,
          color: t.accent,
        ),
        const SizedBox(height: 16),
        AppField(
          label: 'Server URL',
          helper: 'Use the base address, e.g. http://192.168.1.50:8080.',
          child: TextField(
            controller: _url,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: _editEndpoint,
            decoration: appInputDecoration(context, hint: 'http://host:8080'),
          ),
        ),
        if (_url.text.trim().isNotEmpty &&
            !_url.text.trim().toLowerCase().startsWith('https://')) ...[
          const SizedBox(height: 10),
          AppNotice(
            'HTTP does not encrypt prompts or API keys. Use a trusted local network or HTTPS/VPN for remote access.',
            icon: Icons.warning_amber_rounded,
            color: t.orange,
          ),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: PillButton(
            label:
                _working == 'Searching…' ? 'Searching…' : 'Find servers on LAN',
            icon: Icons.wifi_find_rounded,
            onPressed: _busy ? null : _discover,
          ),
        ),
        for (final peer in _peers)
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(peer.url),
            subtitle: Text(
              peer.loaded
                  ? (peer.model.isNotEmpty ? peer.model : 'Model ready')
                  : 'No model ready',
            ),
            trailing: TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      _url.text = peer.url;
                      _editEndpoint(peer.url);
                    },
              child: const Text('Use address'),
            ),
          ),
        const SizedBox(height: 16),
        AppField(
          label: 'API key (optional)',
          helper:
              'A new address clears this field to prevent sending a key to another host.',
          child: TextField(
            controller: _key,
            enabled: !_busy,
            obscureText: !_showKey,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() {
              _models = [];
              _loaded = null;
              _notice = null;
              _error = null;
            }),
            decoration: appInputDecoration(
              context,
              hint: 'Bearer token',
              suffix: IconButton(
                tooltip: _showKey ? 'Hide API key' : 'Show API key',
                icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _showKey = !_showKey),
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        PillButton(
          label: _working == 'Testing…'
              ? 'Testing…'
              : 'Test connection & list models',
          icon: Icons.refresh,
          onPressed: _busy ? null : _test,
        ),
        const SizedBox(height: 16),
        AppField(
          label: 'Model ID',
          helper: _models.isEmpty
              ? 'Test the server to list models, or enter its exact model ID.'
              : 'Pick the model to use for chat.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_models.isNotEmpty) ...[
                DropdownButtonFormField<String>(
                  key: ValueKey('tarkh:$current:${_models.length}'),
                  initialValue: knownModel ? current : null,
                  isExpanded: true,
                  decoration: appInputDecoration(
                    context,
                    hint: 'Models on server',
                  ),
                  items: [
                    for (final name in _models)
                      DropdownMenuItem(
                        value: name,
                        child: Text(name, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) {
                          if (value != null) {
                            setState(() => _model.text = value);
                          }
                        },
                ),
                const SizedBox(height: 8),
              ],
              TextField(
                controller: _model,
                enabled: !_busy,
                autocorrect: false,
                onChanged: (_) => setState(() {}),
                decoration: appInputDecoration(context, hint: 'Exact model ID'),
              ),
            ],
          ),
        ),
        if (_busy) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          AppNotice(_error!, icon: Icons.error_outline, color: t.red),
        ],
        if (_notice != null) ...[
          const SizedBox(height: 12),
          AppNotice(_notice!, icon: Icons.info_outline, color: t.accent),
        ],
        const SizedBox(height: 16),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            PillButton(
              label: 'Save',
              onPressed: _busy ? null : () => _save(activate: false),
            ),
            PillButton(
              primary: true,
              label: 'Save & use for chat',
              onPressed: _busy ? null : () => _save(activate: true),
            ),
          ],
        ),
      ],
    );
  }
}
