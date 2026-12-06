import 'dart:js_interop';
import 'dart:math';
import 'dart:js_interop_unsafe';


import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web/web.dart' as web;

import 'services/browser_fs_interop.dart';
import 'services/crypto_p2p_service.dart';
import 'services/webnas_p2p_service.dart';

void main() {
  runApp(const WebNasApp());
}

class WebNasApp extends StatelessWidget {
  const WebNasApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'WebNAS P2P',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0D9488),
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: const WebNasRouterScreen(),
    );
  }
}

class WebNasRouterScreen extends StatefulWidget {
  const WebNasRouterScreen({super.key});

  @override
  State<WebNasRouterScreen> createState() => _WebNasRouterScreenState();
}

class _WebNasRouterScreenState extends State<WebNasRouterScreen> {
  String? _roomParam;
  String? _keyParam;

  @override
  void initState() {
    super.initState();
    _lerParametrosUrl();
  }

  void _lerParametrosUrl() {
    final hash = web.window.location.hash;
    final query = web.window.location.search;
    final raw = hash.startsWith('#')
        ? hash.substring(1)
        : (query.startsWith('?') ? query.substring(1) : '');

    if (raw.isNotEmpty) {
      final params = Uri.splitQueryString(raw);
      if (params.containsKey('s') && params.containsKey('k')) {
        _roomParam = params['s'];
        _keyParam = params['k'];
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_roomParam != null && _keyParam != null) {
      return ClientUnlockScreen(roomId: _roomParam!, sessionKey: _keyParam!);
    }
    return const HomeScreen();
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final TextEditingController _hostPinCtrl = TextEditingController();
  final TextEditingController _linkCtrl = TextEditingController();
  final TextEditingController _clientPinCtrl = TextEditingController();
  bool _obscureHostPin = true;

  @override
  void initState() {
    super.initState();
    final rng = Random.secure();
    _hostPinCtrl.text = (100000 + rng.nextInt(900000)).toString();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _iniciarComoHost() async {
    final pin = _hostPinCtrl.text.trim();
    if (pin.length < 4) {
      _snack('Define um PIN com pelo menos 4 caracteres.');
      return;
    }

    web.FileSystemDirectoryHandle dirHandle;
    try {
      dirHandle = await BrowserFsInterop.selecionarPasta();
    } on SeletorIndisponivel catch (e) {
      if (!mounted) return;
      if (!e.podeSerCancelamento) {
        _snack('Não foi possível usar essa pasta: ${e.detalhe}\n'
            'Escolhe uma subpasta normal.');
        return;
      }
      final usarPrivado = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Seletor de pasta não abriu'),
          content: const Text(
            'Cancelaste a seleção ou o navegador não conseguiu abrir o '
                'seletor (acontece no antiX/Linux).\n\n'
                'Queres usar o armazenamento privado do navegador? Não é uma '
                'pasta real do disco: os ficheiros ficam dentro do navegador.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Usar armazenamento privado'),
            ),
          ],
        ),
      );
      if (usarPrivado != true) return;
      try {
        dirHandle = await BrowserFsInterop.usarStoragePrivado();
      } catch (e2) {
        _snack('O armazenamento privado também falhou: $e2');
        return;
      }
    } catch (e) {
      _snack('Erro ao selecionar pasta: $e');
      return;
    }

    final rng = Random.secure();
    final roomId = 'nas-${rng.nextInt(99999999).toRadixString(36)}';
    final sessionKey = CryptoP2pService.gerarChaveSessao();

    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => HostActiveScreen(
          dirHandle: dirHandle,
          roomId: roomId,
          sessionKey: sessionKey,
          pin: pin,
        ),
      ),
    );
  }

  /// Extrai (roomId, sessionKey) de qualquer formato de link (#s=..., ?s=... ou s=...)
  (String, String)? _extrairCredenciaisLink(String texto) {
    final limpo = texto.trim();
    String queryPart = limpo;
    final hashIdx = limpo.indexOf('#');
    final queryIdx = limpo.indexOf('?');
    if (hashIdx != -1) {
      queryPart = limpo.substring(hashIdx + 1);
    } else if (queryIdx != -1) {
      queryPart = limpo.substring(queryIdx + 1);
    }
    final params = Uri.splitQueryString(queryPart);
    final s = params['s'];
    final k = params['k'];
    if (s != null && s.isNotEmpty && k != null && k.isNotEmpty) {
      return (s, k);
    }
    return null;
  }

  Future<void> _colarLink() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final texto = data?.text?.trim() ?? '';
    if (texto.isEmpty) {
      _snack('A área de transferência está vazia.');
      return;
    }
    setState(() => _linkCtrl.text = texto);
    final creds = _extrairCredenciaisLink(texto);
    if (creds != null && _clientPinCtrl.text.trim().length < 4 && mounted) {
// Se colou o link mas ainda não escreveu o PIN, abre o ecrã de desbloqueio
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ClientUnlockScreen(
            roomId: creds.$1,
            sessionKey: creds.$2,
          ),
        ),
      );
    }
  }

  /// Usa a câmara + BarcodeDetector nativo do Chrome Android para ler o QR Code
  Future<void> _lerQrCodeNativo() async {
    if (!web.window.has('BarcodeDetector')) {
      _snack('Leitor nativo indisponível neste browser. Usa o botão Colar Link.');
      return;
    }

    final input = web.HTMLInputElement()
      ..type = 'file'
      ..accept = 'image/*'
      ..setAttribute('capture', 'environment');

    input.onChange.listen((_) async {
      final files = input.files;
      if (files == null || files.length == 0) return;
      final file = files.item(0)!;

      try {
        final bitmap = await web.window.createImageBitmap(file).toDart;
        final ctor = web.window.getProperty<JSFunction>('BarcodeDetector'.toJS);
        final detector = ctor.callAsConstructor<JSObject>(
          {'formats': ['qr_code']}.jsify(),
        );
        final resPromise =
        detector.callMethod<JSPromise<JSArray<JSObject>>>('detect'.toJS, bitmap);
        final barcodes = (await resPromise.toDart).toDart;
        bitmap.close();

        if (barcodes.isEmpty) {
          _snack('Nenhum QR Code detetado na foto. Tenta aproximar mais.');
          return;
        }

        final rawValue =
            barcodes.first.getProperty<JSString>('rawValue'.toJS).toDart;
        setState(() => _linkCtrl.text = rawValue);

        final creds = _extrairCredenciaisLink(rawValue);
        if (creds == null) {
          _snack('QR Code lido, mas não é um link WebNAS válido.');
          return;
        }

        if (!mounted) return;
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ClientUnlockScreen(
              roomId: creds.$1,
              sessionKey: creds.$2,
            ),
          ),
        );
      } catch (e) {
        _snack('Não foi possível ler o QR Code: $e');
      }
    });

    input.click();
  }

  void _entrarManualmente() {
    final creds = _extrairCredenciaisLink(_linkCtrl.text);
    final pin = _clientPinCtrl.text.trim();
    if (creds == null) {
      _snack('Link inválido. Cola o link completo (#s=...&k=...).');
      return;
    }
    if (pin.length < 4) {
// Se já tem o link mas não pôs o PIN aqui, vai para o ecrã do PIN
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ClientUnlockScreen(
            roomId: creds.$1,
            sessionKey: creds.$2,
          ),
        ),
      );
      return;
    }

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ClientExplorerScreen(
          roomId: creds.$1,
          sessionKey: creds.$2,
          pin: pin,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('WebNAS P2P — Nuvem Privada Zero-Server')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Icon(
                  Icons.shield_outlined,
                  size: 64,
                  color: Colors.tealAccent,
                ),
                const SizedBox(height: 16),
                const Text(
                  'Partilha direta de pastas entre o PC e o Telemóvel (2FA + AES-256-GCM).',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 16),
                ),
                const SizedBox(height: 24),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          '1. Abrir Pasta neste Computador (Host)',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Define o teu PIN secreto (não vai no QR Code) e escolhe a pasta local:',
                          style: TextStyle(fontSize: 13, color: Colors.white70),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _hostPinCtrl,
                          obscureText: _obscureHostPin,
                          decoration: InputDecoration(
                            labelText: 'PIN Secreto de Acesso (mín. 4 dígitos)',
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              icon: Icon(
                                _obscureHostPin
                                    ? Icons.visibility
                                    : Icons.visibility_off,
                              ),
                              onPressed: () => setState(
                                    () => _obscureHostPin = !_obscureHostPin,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: _iniciarComoHost,
                          icon: const Icon(Icons.folder_shared),
                          label: const Padding(
                            padding: EdgeInsets.symmetric(vertical: 14),
                            child: Text('Selecionar Pasta e Iniciar Host'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          '2. Aceder a um PC Remoto (Cliente)',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.tonalIcon(
                                onPressed: _lerQrCodeNativo,
                                icon: const Icon(Icons.qr_code_scanner),
                                label: const Text('Ler QR Code'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton.icon(
                              onPressed: _colarLink,
                              icon: const Icon(Icons.content_paste),
                              label: const Text('Colar Link'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _linkCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Link da sessão (#s=...&k=...)',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _clientPinCtrl,
                          obscureText: true,
                          decoration: const InputDecoration(
                            labelText: 'PIN Secreto (opcional se usar ecrã seguinte)',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: _entrarManualmente,
                          icon: const Icon(Icons.login),
                          label: const Text('Desbloquear Disco Remoto'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class ClientUnlockScreen extends StatefulWidget {
  final String roomId;
  final String sessionKey;

  const ClientUnlockScreen({
    super.key,
    required this.roomId,
    required this.sessionKey,
  });

  @override
  State<ClientUnlockScreen> createState() => _ClientUnlockScreenState();
}

class _ClientUnlockScreenState extends State<ClientUnlockScreen> {
  final TextEditingController _pinCtrl = TextEditingController();
  bool _obscure = true;

  void _desbloquear() {
    final pin = _pinCtrl.text.trim();
    if (pin.length < 4) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Digita o PIN de acesso (mín. 4 dígitos).')),
      );
      return;
    }

    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => ClientExplorerScreen(
          roomId: widget.roomId,
          sessionKey: widget.sessionKey,
          pin: pin,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Desbloquear WebNAS')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Icon(
                      Icons.lock_person,
                      size: 56,
                      color: Colors.tealAccent,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Sala detetada: ${widget.roomId}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Introduz o PIN definido no computador para derivar a chave AES-256-GCM:',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: Colors.white70),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _pinCtrl,
                      obscureText: _obscure,
                      autofocus: true,
                      onSubmitted: (_) => _desbloquear(),
                      decoration: InputDecoration(
                        labelText: 'PIN Secreto',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscure ? Icons.visibility : Icons.visibility_off,
                          ),
                          onPressed: () => setState(() => _obscure = !_obscure),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: _desbloquear,
                      icon: const Icon(Icons.vpn_key),
                      label: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text('Ligar ao Computador'),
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

class HostActiveScreen extends StatefulWidget {
  final web.FileSystemDirectoryHandle dirHandle;
  final String roomId;
  final String sessionKey;
  final String pin;

  const HostActiveScreen({
    super.key,
    required this.dirHandle,
    required this.roomId,
    required this.sessionKey,
    required this.pin,
  });

  @override
  State<HostActiveScreen> createState() => _HostActiveScreenState();
}

class _HostActiveScreenState extends State<HostActiveScreen> {
  late final WebNasP2pService _service;

  String get _deepLink {
    final baseUrl = web.window.location.href.split('#').first.split('?').first;
    return '$baseUrl#s=${widget.roomId}&k=${widget.sessionKey}';
  }

  @override
  void initState() {
    super.initState();
    _service = WebNasP2pService(
      roomId: widget.roomId,
      sessionKey: widget.sessionKey,
      isHost: true,
    );
    _service.iniciarHost(widget.dirHandle, widget.pin);
  }

  Future<void> _importar({required bool pasta}) async {
    final n = pasta
        ? await BrowserFsInterop.importarPastaParaDisco(widget.dirHandle)
        : await BrowserFsInterop.importarFicheirosParaDisco(widget.dirHandle);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$n ficheiro(s) importado(s).')),
    );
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
        title: Text('Host Ativo — Pasta: ${widget.dirHandle.name}'),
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
                          : (_service.conectado
                          ? Icons.check_circle
                          : Icons.sync),
                      color: _service.bloqueadoPorSeguranca
                          ? Colors.redAccent
                          : (_service.conectado ? Colors.green : const Color(0xFF38BDF8)),
                    ),
                    label: Text(_service.status),
                  ),
                  if (BrowserFsInterop.usandoStoragePrivado) ...[
                    const SizedBox(height: 12),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          children: [
                            const Text(
                              'A partilhar o armazenamento privado do navegador '
                                  '(não é uma pasta real do disco).',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Colors.orangeAccent),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              children: [
                                OutlinedButton.icon(
                                  onPressed: () => _importar(pasta: false),
                                  icon: const Icon(Icons.upload_file),
                                  label: const Text('Importar ficheiros'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: () => _importar(pasta: true),
                                  icon: const Icon(Icons.drive_folder_upload),
                                  label: const Text('Importar pasta'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  if (_service.tentativasFalhadas > 0 &&
                      !_service.bloqueadoPorSeguranca) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Aviso: ${_service.tentativasFalhadas}/${WebNasP2pService.maxTentativasPin} tentativas falhadas.',
                      style: const TextStyle(color: Colors.orangeAccent),
                    ),
                  ],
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
                      'PIN Secreto desta sessão: ${widget.pin}',
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 3,
                        color: Colors.tealAccent,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '(O PIN não está incluído no QR Code)',
                      style: TextStyle(fontSize: 12, color: Colors.white54),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          _deepLink,
                          style: const TextStyle(fontSize: 12),
                        ),
                        IconButton(
                          icon: const Icon(Icons.copy),
                          tooltip: 'Copiar Link',
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: _deepLink));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Link copiado!'),
                              ),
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
                      child: LinearProgressIndicator(
                        value: _service.transferenciaProgresso,
                      ),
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
class ClientExplorerScreen extends StatefulWidget {
  final String roomId;
  final String sessionKey;
  final String pin;

  const ClientExplorerScreen({
    super.key,
    required this.roomId,
    required this.sessionKey,
    required this.pin,
  });

  @override
  State<ClientExplorerScreen> createState() => _ClientExplorerScreenState();
}

class _ClientExplorerScreenState extends State<ClientExplorerScreen> {
  late final WebNasP2pService _service;

  @override
  void initState() {
    super.initState();
    _service = WebNasP2pService(
      roomId: widget.roomId,
      sessionKey: widget.sessionKey,
      isHost: false,
    );
    _service.iniciarCliente(widget.pin);
  }

  @override
  void dispose() {
    _service.dispose();
    super.dispose();
  }

  void _escolherEEnviar({required bool pasta}) {
    final input = web.HTMLInputElement()
      ..type = 'file'
      ..multiple = true;
    if (pasta) input.setAttribute('webkitdirectory', '');

    input.onChange.listen((_) {
      final list = input.files;
      final files = <web.File>[];
      if (list != null) {
        for (var i = 0; i < list.length; i++) {
          final f = list.item(i);
          if (f != null) files.add(f);
        }
      }
      if (files.isNotEmpty) _service.enviarFicheirosParaHost(files);
    });
    input.click();
  }

  void _fazerUpload() => _escolherEEnviar(pasta: false);
  void _fazerUploadPasta() => _escolherEEnviar(pasta: true);

  Future<void> _dialogNovaPasta() async {
    final ctrl = TextEditingController();
    final nome = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nova Pasta'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Nome da pasta'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Criar'),
          ),
        ],
      ),
    );
    if (nome != null && nome.isNotEmpty) {
      _service.criarPastaRemota(nome);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _service,
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(
            title: Text(
              _service.currentPath.isEmpty
                  ? 'WebNAS (Raiz)'
                  : '/${_service.currentPath.join("/")}',
            ),
            actions: [
              IconButton(
                icon: const Icon(Icons.create_new_folder),
                tooltip: 'Nova Pasta',
                onPressed: _service.conectado ? _dialogNovaPasta : null,
              ),
              IconButton(
                icon: const Icon(Icons.upload_file),
                tooltip: 'Enviar Ficheiros para o PC',
                onPressed: _service.conectado ? _fazerUpload : null,
              ),
              IconButton(
                icon: const Icon(Icons.drive_folder_upload),
                tooltip: 'Enviar Pasta para o PC',
                onPressed: _service.conectado ? _fazerUploadPasta : null,
              ),
              IconButton(
                icon: const Icon(Icons.refresh),
                onPressed: _service.conectado
                    ? () => _service.pedirListaPasta(_service.currentPath)
                    : null,
              ),
            ],
          ),
          body: Column(
            children: [
              Container(
                width: double.infinity,
                color: _service.conectado
                    ? const Color(0xFF065F46)
                    : const Color(0xFF1E3A8A),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(_service.status, textAlign: TextAlign.center),
              ),
              if (_service.ultimoErro != null)
                Container(
                  width: double.infinity,
                  color: const Color(0xFF7F1D1D),
                  padding: const EdgeInsets.all(8),
                  child: Text(_service.ultimoErro!, textAlign: TextAlign.center),
                ),
              if (_service.ficheiroEmTransferencia != null) ...[
                LinearProgressIndicator(value: _service.transferenciaProgresso),
                Padding(
                  padding: const EdgeInsets.all(4),
                  child: Text('A transferir: ${_service.ficheiroEmTransferencia}'),
                ),
              ],
              if (_service.currentPath.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.arrow_upward),
                  title: const Text('.. (Voltar)'),
                  onTap: () {
                    final pai = List<String>.from(_service.currentPath)
                      ..removeLast();
                    _service.pedirListaPasta(pai);
                  },
                ),
              Expanded(
                child: !_service.conectado
                    ? const Center(child: CircularProgressIndicator())
                    : ListView.builder(
                  itemCount: _service.itensAtuais.length,
                  itemBuilder: (context, index) {
                    final item = _service.itensAtuais[index];
                    return ListTile(
                      leading: Icon(
                        item.eDiretorio
                            ? Icons.folder
                            : Icons.insert_drive_file,
                        color: item.eDiretorio
                            ? Colors.amber
                            : Colors.tealAccent,
                      ),
                      title: Text(item.nome),
                      subtitle: item.eDiretorio
                          ? const Text('Pasta')
                          : Text(_formatarBytes(item.tamanho)),
                      onTap: () {
                        if (item.eDiretorio) {
                          _service.pedirListaPasta(
                            [..._service.currentPath, item.nome],
                          );
                        } else {
                          _service.pedirFicheiro(
                            item.nome,
                            action: 'open',
                          );
                        }
                      },
                      trailing: PopupMenuButton<String>(
                        onSelected: (op) {
                          if (op == 'download') {
                            _service.pedirFicheiro(
                              item.nome,
                              action: 'download',
                            );
                          } else if (op == 'delete') {
                            _service.eliminarRemoto(item.nome);
                          }
                        },
                        itemBuilder: (_) => [
                          if (!item.eDiretorio)
                            const PopupMenuItem(
                              value: 'download',
                              child: Text('Descarregar'),
                            ),
                          const PopupMenuItem(
                            value: 'delete',
                            child: Text('Eliminar'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  String _formatarBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}