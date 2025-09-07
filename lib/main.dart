import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'dart:ui' as ui; // registerViewFactory (Web)
import 'package:web/web.dart' as web; // remplace dart:html
import 'package:flutter_dropzone/flutter_dropzone.dart';
import 'dart:ui_web' as ui_web;
import 'dart:ui_web' as ui_web show platformViewRegistry;
import 'dart:js_interop';
import 'dart:js_util' show allowInterop;
import 'package:flutter/services.dart';

void main() {
  runApp(const PdfReaderApp());
}

class PdfReaderApp extends StatelessWidget {
  const PdfReaderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Lecteur PDF — MVP',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo),
      home: const MyHomePage(title: 'Lecteur PDF — MVP'),
    );
  }
}

class MyHomePage extends StatelessWidget {
  const MyHomePage({super.key, required this.title});
  final String title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: const _DropAreaStub(),
    );
  }
}

// ================== ZONE DE DÉPÔT & VIEWER ==================

class _DropAreaStub extends StatefulWidget {
  const _DropAreaStub();

  @override
  State<_DropAreaStub> createState() => _DropAreaStubState();
}

class _DropAreaStubState extends State<_DropAreaStub> {
  // --- ÉTAT ---
  DropzoneViewController? _dropzone;
  String? _blobUrl, _currentFileName, _currentFileKey;
  bool _isHovering = false;
  late final web.EventListener _onDragOver;

  // PDF.js (iframe)
  web.HTMLIFrameElement? _iframe;
  String? _pendingViewerUrl;

  // Activer la zone de drop seulement pendant un vrai drag de fichier
  bool _dragActive = false;

  // Références des listeners (pour pouvoir les retirer dans dispose)
  late final web.EventListener _onDragEnter;
  late final web.EventListener _onDragEnd;

  @override
  void initState() {
    super.initState();

    // Enregistre la factory de l'iframe PDF.js (Flutter Web)
    ui_web.platformViewRegistry.registerViewFactory('pdfjs-iframe', (
      int viewId,
    ) {
      _iframe = web.HTMLIFrameElement()
        ..style.border = '0'
        ..style.width = '100%'
        ..style.height = '100%';

      // Si on a déjà une URL en attente (pendant le 1er drop),
      // on la met tout de suite ; sinon, viewer "vide".
      _iframe!.src = _pendingViewerUrl ?? '/pdfjs/viewer.html';
      return _iframe!;
    });

    // --- Listeners globaux : activer la dropzone pendant un vrai drag ---
    // IMPORTANT : ne pas capter 'drop' ici, pour laisser DropzoneView le recevoir.

    _onDragEnter = ((web.Event event) {
      event.preventDefault(); // autorise le drop et évite la nav par défaut
      if (mounted && !_dragActive) setState(() => _dragActive = true);
    }).toJS;

    _onDragOver = ((web.Event event) {
      event.preventDefault(); // maintient l'état drag et bloque la nav
      if (mounted && !_dragActive) setState(() => _dragActive = true);
    }).toJS;

    _onDragEnd = ((web.Event event) {
      if (mounted && _dragActive) setState(() => _dragActive = false);
    }).toJS;

    web.window.addEventListener('dragenter', _onDragEnter);
    web.window.addEventListener('dragover', _onDragOver);
    web.window.addEventListener('dragend', _onDragEnd);
  }

  @override
  void dispose() {
    // Nettoyage : détacher les listeners globaux (web)
    web.window.removeEventListener('dragenter', _onDragEnter);
    web.window.removeEventListener('dragend', _onDragEnd);
    web.window.removeEventListener('dragover', _onDragOver);

    super.dispose();
  }

  Future<void> _handleDropFile(DropzoneFileInterface file) async {
    try {
      final ctrl = _dropzone;
      if (ctrl == null) return;

      // 1) Infos de base
      final mime = await ctrl.getFileMIME(file);
      final name = await ctrl.getFilename(file);
      final size = await ctrl.getFileSize(file);

      // 2) Type non supporté ?
      if (!mime.toLowerCase().contains('pdf')) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Fichier non supporté : $name ($mime)')),
          );
        }
        return;
      }

      // 3) Clé d'identification du fichier
      final newKey = '$name|$size';

      // 4) Même fichier que celui déjà affiché ?
      if (_currentFileKey == newKey) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Ce fichier est déjà chargé.')),
          );
        }
        return;
      }

      // 5) Décider s'il faut charger directement ou demander confirmation
      if (_currentFileKey == null) {
        // C'est le premier fichier, on le charge directement.
        await _loadFile(file, newKey: newKey);
      } else {
        // Un fichier est déjà présent, on demande confirmation.
        final replace = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('Remplacer le document ?'),
                content: Text(
                  'Ancien : ${_currentFileName ?? '—'}\nNouveau : $name',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('Annuler'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(ctx).pop(true),
                    child: const Text('Remplacer'),
                  ),
                ],
              ),
            ) ??
            false;

        if (replace) {
          // L'utilisateur a confirmé, on charge le nouveau fichier.
          await _loadFile(file, newKey: newKey);
        } else {
          // L'utilisateur a annulé.
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Remplacement annulé.')),
            );
          }
        }
      }

    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Erreur lors du chargement : $e')),
        );
      }
    } finally {
      // Toujours réactiver le scroll/clic dans le viewer
      _iframe?.style.pointerEvents = 'auto';
    }
  }

  /// Charge le fichier, met à jour l'état et l'UI.
  Future<void> _loadFile(DropzoneFileInterface file, {required String newKey}) async {
    final ctrl = _dropzone;
    if (ctrl == null) return;

    // Libérer l’ancienne Blob URL si présente
    if (_blobUrl != null) {
      await ctrl.releaseFileUrl(_blobUrl!);
    }

    // Créer la nouvelle Blob URL et récupérer les infos
    final url = await ctrl.createFileUrl(file);
    final name = await ctrl.getFilename(file);

    // Mettre à jour l’état local
    setState(() {
      _blobUrl = url;
      _currentFileName = name;
      _currentFileKey = newKey;
      _isHovering = false;
    });

    // Préparer et appliquer l’URL du viewer
    final viewerUrl = '/pdfjs/viewer.html?file=${Uri.encodeFull(url)}';
    _pendingViewerUrl = viewerUrl;

    // Si l'iframe n'est pas encore prête, on applique après le build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_iframe != null && _pendingViewerUrl != null) {
        _iframe!.src = _pendingViewerUrl!;
      }
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Fichier prêt : $name')),
      );
    }
  }

  /// Supprime le fichier actuel et réinitialise l'état.
  void _deleteCurrentFile() {
    if (_blobUrl == null) return; // Rien à supprimer

    // Libérer l'ancienne Blob URL
    if (_dropzone != null && _blobUrl != null) {
      _dropzone!.releaseFileUrl(_blobUrl!);
    }

    // Réinitialiser l'état
    setState(() {
      _blobUrl = null;
      _currentFileName = null;
      _currentFileKey = null;
      _pendingViewerUrl = '/pdfjs/viewer.html'; // Remettre le viewer "vide"
    });

    // Mettre à jour l'iframe
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_iframe != null) {
        _iframe!.src = _pendingViewerUrl!;
      }
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Fichier supprimé.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1000),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            // --- Bouton de suppression ---
            if (_blobUrl != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8.0),
                child: Material(
                  color: Colors.transparent,
                  child: IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'Supprimer le fichier',
                    onPressed: _deleteCurrentFile,
                    splashRadius: 20,
                    color: Colors.black54,
                    style: IconButton.styleFrom(
                      backgroundColor: const Color(0xFFF5F6FA),
                      shape: const CircleBorder(),
                      side: const BorderSide(color: Color(0xFFCBD2E0)),
                    ),
                  ),
                ),
              ),

            MouseRegion(
              onEnter: (_) => setState(() => _isHovering = true),
              onExit: (_) => setState(() => _isHovering = false),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  curve: Curves.easeOut,
                  decoration: BoxDecoration(
                    color: _isHovering
                        ? const Color(0xFFF0F3FF)
                        : const Color(0xFFF5F6FA),
                    border: Border.all(
                      color: _isHovering
                          ? const Color(0xFF5B6CFF)
                          : const Color(0xFFCBD2E0),
                      width: _isHovering ? 2 : 1,
                    ),
                    boxShadow: _isHovering
                        ? [
                            BoxShadow(
                              color: const Color(0xFF5B6CFF).withOpacity(0.20),
                              blurRadius: 16,
                              spreadRadius: 1,
                            ),
                          ]
                        : const [],
                    borderRadius: BorderRadius.circular(16),
                  ),
                  // ⬇️ Le Stack garantit le scroll quand pas de drag, et le drop pendant le drag
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // Calque 1 : contenu (message ou viewer)
                      if (_blobUrl == null)
                        _DropAreaContent(
                          isHovering: _isHovering,
                          fileName: _currentFileName,
                          hasBlobUrl: false,
                        )
                      else
                        const HtmlElementView(viewType: 'pdfjs-iframe'),

                      // Calque 2 : overlay visuel au survol (optionnel)
                      if (_isHovering && _blobUrl == null) // Seulement si pas de PDF
                        IgnorePointer(
                          ignoring: true,
                          child: Container(
                            decoration: BoxDecoration(
                              color: const Color(0xFF3B5BDB).withOpacity(0.06),
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                        ),

                      // --- Calque 3 : DropzoneView n'existe QUE pendant un vrai drag ---
                      if (_dragActive)
                        Positioned.fill(
                          child: DropzoneView(
                            mime: const ['application/pdf'],
                            onCreated: (c) => _dropzone = c,
                            onHover: () {
                              setState(() {
                                _isHovering = true;
                                _iframe?.style.pointerEvents = 'none';
                              });
                            },
                            onLeave: () {
                              setState(() {
                                _isHovering = false;
                                _iframe?.style.pointerEvents = 'auto';
                              });
                            },
                            onDropFile: (file) async {
                              await _handleDropFile(file);
                              _iframe?.style.pointerEvents = 'auto';
                              if (mounted) {
                                setState(() {
                                  _isHovering = false;
                                  _dragActive = false;
                                });
                              }
                            },
                            onError: (err) =>
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('Erreur dropzone: $err')),
                                ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Petit widget d’affichage du message
class _DropAreaContent extends StatelessWidget {
  const _DropAreaContent({
    required this.isHovering,
    this.fileName,
    this.hasBlobUrl = false,
  });

  final bool isHovering;
  final String? fileName;
  final bool hasBlobUrl;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.picture_as_pdf,
            size: 72,
            color: isHovering ? const Color(0xFF3B5BDB) : null,
          ),
          const SizedBox(height: 16),
          Text(
            'Glissez votre document ici',
            style: textTheme.titleLarge?.copyWith(
              fontWeight: isHovering ? FontWeight.w600 : FontWeight.w500,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            'La prévisualisation et la lecture apparaîtront dans cette zone',
            style: textTheme.bodyMedium?.copyWith(
              color: isHovering
                  ? const Color(0xFF3B5BDB).withOpacity(0.7)
                  : Colors.black54,
            ),
            textAlign: TextAlign.center,
          ),
          if (fileName != null) ...[
            const SizedBox(height: 24),
            const Divider(),
            const SizedBox(height: 12),
            Text(
              hasBlobUrl ? 'Fichier prêt : $fileName' : 'Analyse du fichier…',
              style: textTheme.bodyLarge,
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }
}
