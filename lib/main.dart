import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:qr_flutter/qr_flutter.dart';

import 'services/crypto_p2p_service.dart';
import 'services/webnas_p2p_service.dart';

void main() {
  runApp(const WebNasLinuxHostApp());
}

class WebNasLinuxHostApp extends StatelessWidget {
  const WebNasLinuxHostApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'WebNAS Host Linux',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0D9488),
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: const LinuxHostSetupScreen(),
    );
  }
}

class LinuxHostSetupScreen extends StatefulWidget {
  const LinuxHostSetupScreen({super.key});

  @override
  State<LinuxHostSetupScreen> createState() => _LinuxHostSetupScreenState();
}

class _LinuxHostSetupScreenState extends State<LinuxHostSetupScreen> {
  final TextEditingController _pinCtrl = TextEditingController();
  final TextEditingController _pathCtrl = TextEditingController();
  final TextEditingController _webUrlCtrl = TextEditingController(
    text: 'https://github.io',
  );
  bool _obscurePin = true;

  @override
  void initState() {
    super.initState();
    final rng = Random.secure();
    _pinCtrl.text = (100000 + rng.nextInt(900000)).toString();
    final home = Platform.environment['HOME'] ?? '/home';
    _pathCtrl.text = p.join(home, 'WebNAS');
  }

  Future<void> _escolherPastaDialogo() async {
    try {
      final escolhida = await FilePicker.platform.getDirectoryPath();
      if (escolhida != null && escolhida.isNotEmpty) {
        setState(() => _pathCtrl.text = escolhida);
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Diálogo gráfico indisponível — escreve o caminho acima.'),
        ),
      );
    }
  }

  Future<void> _iniciarServidor() async {
    final pin = _pinCtrl.text.trim();
    final caminho = _pathCtrl.text.trim();
    final webUrl = _webUrlCtrl.text.trim();

    if (pin.length < 4) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Define um PIN com pelo menos 4 dígitos.')),
      );
      return;
    }
    if (caminho.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Indica o caminho da pasta a partilhar.')),
      );
      return;
    }

    final dir = Directory(caminho);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    final rng = Random.secure();
    final roomId = 'nas-${rng.nextInt(99999999).toRadixString(36)}';
    final sessionKey = CryptoP2pService.gerarChaveSessao();

    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LinuxHostActiveScreen(
          dir: dir,
          roomId: roomId,
          sessionKey: sessionKey,
          pin: pin,
          baseWebUrl: webUrl,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('WebNAS P2P — Servidor Nativo Linux')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Icon(Icons.dns, size: 56, color: Colors.tealAccent),
                    const SizedBox(height: 12),
                    const Text(
                      'Host Nativo (antiX / BMAX B1)',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 20),
                    TextField(
                      controller: _pathCtrl,
                      decoration: InputDecoration(
                        labelText: 'Pasta Real no Disco Linux',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.folder_open),
                          tooltip: 'Procurar Pasta',
                          onPressed: _escolherPastaDialogo,
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _pinCtrl,
                      obscureText: _obscurePin,
                      decoration: InputDecoration(
                        labelText: 'PIN Secreto (não vai no QR Code)',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscurePin ? Icons.visibility : Icons.visibility_off,
                          ),
                          onPressed: () => setState(() => _obscurePin = !_obscurePin),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _webUrlCtrl,
                      decoration: const InputDecoration(
                        labelText: 'URL do Cliente Web (GitHub Pages)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: _iniciarServidor,
                      icon: const Icon(Icons.play_arrow),
                      label: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 14),
                        child: Text('Iniciar Servidor P2P'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class LinuxHostActiveScreen extends StatefulWidget {
  final Directory dir;
  final String roomId;
  final String sessionKey;
  final String pin;
  final String baseWebUrl;

  const LinuxHostActiveScreen({
    super.key,
    required this.dir,
    required this.roomId,
    required this.sessionKey,
    required this.pin,
    required this.baseWebUrl,
  });

  @override
  State<LinuxHostActiveScreen> createState() => _LinuxHostActiveScreenState();
}

class _LinuxHostActiveScreenState extends State<LinuxHostActiveScreen> {
  late final WebNasP2pService _service;

  String get _deepLink {
    final cleanBase = widget.baseWebUrl.split('#').first.split('?').first;
    return '$cleanBase#s=${widget.roomId}&k=${widget.sessionKey}';
  }

  @override
  void initState() {
    super.initState();
    _service = WebNasP2pService(
      roomId: widget.roomId,
      sessionKey: widget.sessionKey,
    );
    _service.iniciarHost(widget.dir, widget.pin);
  }

  @override
  void dispose() {
    _service.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Ativo: ${widget.dir.path}'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
              onPressed: () {
                _service.encerrarSessao();
                Navigator.of(context).pop();
              },
              icon: const Icon(Icons.power_settings_new),
              label: const Text('Fechar Porta'),
            ),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: _service,
        builder: (context, _) {
          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Chip(
                    avatar: Icon(
                      _service.bloqueadoPorSeguranca
                          ? Icons.gpp_bad
                          : (_service.conectado ? Icons.check_circle : Icons.sync),
                      color: _service.bloqueadoPorSeguranca
                          ? Colors.redAccent
                          : (_service.conectado ? Colors.green : Colors.lightBlueAccent),
                    ),
                    label: Text(_service.status),
                  ),
                  const SizedBox(height: 20),
                  if (!_service.bloqueadoPorSeguranca) ...[
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: QrImageView(
                        data: _deepLink,
                        version: QrVersions.auto,
                        size: 220,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'PIN Secreto: ${widget.pin}',
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 3,
                        color: Colors.tealAccent,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(_deepLink, style: const TextStyle(fontSize: 12)),
                        IconButton(
                          icon: const Icon(Icons.copy),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: _deepLink));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Link copiado!')),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                  if (_service.ficheiroEmTransferencia != null) ...[
                    const SizedBox(height: 20),
                    SizedBox(
                      width: 320,
                      child: LinearProgressIndicator(value: _service.transferenciaProgresso),
                    ),
                    const SizedBox(height: 6),
                    Text('A transferir: ${_service.ficheiroEmTransferencia}'),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}