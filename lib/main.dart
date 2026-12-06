import 'dart:js_interop';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web/web.dart' as web;

import 'services/browser_fs_interop.dart';
import 'services/crypto_p2p_service.dart';
import 'services/webnas_p2p_service.dart';
import 'models/disco_item.dart';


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

  Future<void> _iniciarComoHost() async {
    final pin = _hostPinCtrl.text.trim();
    if (pin.length < 4) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Define um PIN com pelo menos 4 caracteres.'),
        ),
      );
      return;
    }

    try {
      final dirHandle = await BrowserFsInterop.selecionarPasta();
      // Se ativou o Disco Virtual (Linux/antiX) e está vazio, oferece escolha imediata
      if (BrowserFsInterop.usandoStoragePrivado && mounted) {
        final existentes = await BrowserFsInterop.listarItens(dirHandle, []);
        if (existentes.isEmpty && mounted) {
          final acao = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Disco Virtual (Linux)'),
              content: const Text(
                'O teu navegador Linux bloqueou o acesso direto às pastas do sistema.\n'
                    'Queres escolher ficheiros ou uma pasta do computador para partilhar agora?',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'pular'),
                  child: const Text('Abrir Vazio'),
                ),
                OutlinedButton.icon(
                  onPressed: () => Navigator.pop(ctx, 'ficheiros'),
                  icon: const Icon(Icons.upload_file),
                  label: const Text('Ficheiros'),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.pop(ctx, 'pasta'),
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Escolher Pasta'),
                ),
              ],
            ),
          );

          if (acao == 'ficheiros') {
            await BrowserFsInterop.importarFicheirosParaDisco(dirHandle, []);
          } else if (acao == 'pasta') {
            await BrowserFsInterop.importarPastaParaDisco(dirHandle, []);
          }
        }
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
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Seleção cancelada ou browser não suportado: $e'),
        ),
      );
    }
  }

  void _entrarManualmente() {
    final texto = _linkCtrl.text.trim();
    final pin = _clientPinCtrl.text.trim();
    final idx = texto.indexOf('#');
    if (idx == -1 || pin.length < 4) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Cola o link completo e digita o PIN (mín. 4 dígitos).'),
        ),
      );
      return;
    }
    final params = Uri.splitQueryString(texto.substring(idx + 1));
    final s = params['s'];
    final k = params['k'];
    if (s == null || k == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Link inválido.')),
      );
      return;
    }

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ClientExplorerScreen(
          roomId: s,
          sessionKey: k,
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
                            labelText: 'PIN Secreto',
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

  final List<String> _hostPath = [];
  int _refreshCounter = 0;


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

  @override
  void dispose() {
    _service.dispose();
    super.dispose();
  }

  Future<void> _criarNovaPastaHost() async {
    final ctrl = TextEditingController();
    final nome = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nova Pasta no Disco Virtual'),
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
      await BrowserFsInterop.criarPasta(widget.dirHandle, _hostPath, nome);
      if (mounted) setState(() => _refreshCounter++);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          BrowserFsInterop.usandoStoragePrivado
              ? 'Host Ativo — Disco Virtual (Linux)'
              : 'Host Ativo — Pasta: ${widget.dirHandle.name}',
        ),
        actions: [
          if (BrowserFsInterop.usandoStoragePrivado) ...[
            IconButton(
              icon: const Icon(Icons.create_new_folder),
              tooltip: 'Nova Pasta',
              onPressed: _criarNovaPastaHost,
            ),
            IconButton(
              icon: const Icon(Icons.upload_file),
              tooltip: 'Importar Ficheiros para esta Pasta',
              onPressed: () async {
                final qtd = await BrowserFsInterop.importarFicheirosParaDisco(
                  widget.dirHandle,
                  _hostPath,
                );
                if (qtd > 0 && mounted) {
                  setState(() => _refreshCounter++);
                }
              },
            ),
            IconButton(
              icon: const Icon(Icons.drive_folder_upload),
              tooltip: 'Importar Pasta Inteira para esta Pasta',
              onPressed: () async {
                final qtd = await BrowserFsInterop.importarPastaParaDisco(
                  widget.dirHandle,
                  _hostPath,
                );
                if (qtd > 0 && mounted) {
                  setState(() => _refreshCounter++);
                }
              },
            ),
          ],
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
                          : (_service.conectado ? Colors.green : Colors.amber),
                    ),
                    label: Text(_service.status),
                  ),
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
                  if (BrowserFsInterop.usandoStoragePrivado) ...[
                    const SizedBox(height: 24),
                    const Divider(),
                    Text(
                      _hostPath.isEmpty
                          ? 'Disco Virtual: / (Raiz)'
                          : 'Disco Virtual: /${_hostPath.join("/")}',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 460),
                      child: Column(
                        children: [
                          if (_hostPath.isNotEmpty)
                            ListTile(
                              leading: const Icon(Icons.arrow_upward),
                              title: const Text('.. (Voltar)'),
                              onTap: () => setState(() => _hostPath.removeLast()),
                            ),
                          FutureBuilder<List<DiscoItem>>(
                            key: ValueKey('${_hostPath.join("/")}_${_refreshCounter}_${_service.revisaoDisco}'),
                            future: BrowserFsInterop.listarItens(widget.dirHandle, _hostPath),
                            builder: (context, snapshot) {
                              if (snapshot.connectionState == ConnectionState.waiting && !snapshot.hasData) {
                                return const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: CircularProgressIndicator(),
                                );
                              }
                              final itens = snapshot.data ?? [];
                              if (itens.isEmpty) {
                                return const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: Text(
                                    'Pasta vazia. Use os botões no topo para importar ou envie pelo telemóvel.',
                                    style: TextStyle(color: Colors.white54, fontSize: 13),
                                  ),
                                );
                              }
                              return ListView.builder(
                                shrinkWrap: true,
                                physics: const NeverScrollableScrollPhysics(),
                                itemCount: itens.length,
                                itemBuilder: (context, index) {
                                  final item = itens[index];
                                  return ListTile(
                                    leading: Icon(
                                      item.eDiretorio ? Icons.folder : Icons.insert_drive_file,
                                      color: item.eDiretorio ? Colors.amber : Colors.tealAccent,
                                    ),
                                    title: Text(item.nome),
                                    onTap: item.eDiretorio
                                        ? () => setState(() => _hostPath.add(item.nome))
                                        : null,
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (!item.eDiretorio)
                                          IconButton(
                                            icon: const Icon(Icons.download),
                                            tooltip: 'Guardar no PC (antiX)',
                                            onPressed: () =>
                                                BrowserFsInterop.exportarFicheiroDoDisco(
                                                  widget.dirHandle,
                                                  _hostPath,
                                                  item.nome,
                                                ),
                                          ),
                                        IconButton(
                                          icon: const Icon(
                                            Icons.delete_outline,
                                            color: Colors.redAccent,
                                          ),
                                          tooltip: 'Eliminar',
                                          onPressed: () async {
                                            await BrowserFsInterop.eliminarItem(
                                              widget.dirHandle,
                                              _hostPath,
                                              item.nome,
                                            );
                                            if (mounted) {
                                              setState(() => _refreshCounter++);
                                            }
                                          },
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              );
                            },
                          ),
                        ],
                      ),
                    ),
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

  Future<void> _fazerUpload() async {
    final input =
    web.document.createElement('input') as web.HTMLInputElement;
    input.type = 'file';
    input.click();

    input.onChange.listen((_) async {
      final files = input.files;
      if (files == null || files.length == 0) return;
      final file = files.item(0)!;
      final arrayBuf = await file.arrayBuffer().toDart;
      final bytes = arrayBuf.toDart.asUint8List();
      await _service.enviarFicheiroParaHost(
        file.name,
        bytes,
        file.type.isEmpty ? 'application/octet-stream' : file.type,
      );
    });
  }

  Future<void> _fazerUploadPasta() async {
    final input = web.HTMLInputElement()
      ..type = 'file'
      ..setAttribute('webkitdirectory', '')
      ..multiple = true;

    input.onChange.listen((_) async {
      final files = input.files;
      if (files == null || files.length == 0) return;

      final basePath = List<String>.from(_service.currentPath);
      final pastasCriadas = <String>{};

      for (int i = 0; i < files.length; i++) {
        final file = files.item(i);
        if (file == null) continue;

        final partes = file.webkitRelativePath.split('/');
        final nomeFicheiro = partes.last;
        final subpastas = partes.length > 1
            ? partes.sublist(0, partes.length - 1)
            : <String>[];

        final destino = [...basePath];
        for (final pasta in subpastas) {
          final chave = '${destino.join("/")}/$pasta';
          if (!pastasCriadas.contains(chave)) {
            _service.criarPastaRemotaNoCaminho(destino, pasta);
            pastasCriadas.add(chave);
          }
          destino.add(pasta);
        }

        final arrayBuf = await file.arrayBuffer().toDart;
        final bytes = arrayBuf.toDart.asUint8List();
        await _service.enviarFicheiroParaHost(
          nomeFicheiro,
          bytes,
          file.type.isEmpty ? 'application/octet-stream' : file.type,
          subPath: destino,
        );
      }
    });

    input.click();
  }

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
                icon: const Icon(Icons.drive_folder_upload),
                tooltip: 'Enviar Pasta para o PC',
                onPressed: _service.conectado ? _fazerUploadPasta : null,
              ),
              IconButton(
                icon: const Icon(Icons.upload_file),
                tooltip: 'Enviar Ficheiro para o PC',
                onPressed: _service.conectado ? _fazerUpload : null,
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
                    ? const Color(0xFF065F46) // Verde esmeralda escuro sólido
                    : const Color(0x28F7C6FF),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Text(
                  _service.status,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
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
