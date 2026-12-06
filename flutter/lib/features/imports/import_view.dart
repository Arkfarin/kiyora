import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/kiyora_theme.dart';
import '../../core/bridge/generated/api/jobs.dart' as jobs;
import '../../core/notifications/user_error.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/sync_capabilities.dart';
import '../library/track_actions.dart';
import 'import_selection.dart';
import 'import_editor.dart';

class ImportView extends StatefulWidget {
  const ImportView({super.key, required this.backend, this.selection});
  final BackendController backend;
  final ImportSelection? selection;
  @override
  State<ImportView> createState() => _ImportViewState();
}

class _ImportViewState extends State<ImportView> {
  late Future<List<jobs.Job>> _jobs;
  Future<List<jobs.Job>>? _jobsInFlight;
  Timer? _jobsRefreshTimer;
  bool _jobsRefreshRequested = false;
  bool _selecting = false;
  late final ImportSelection _selection;
  BackendController get b => widget.backend;
  @override
  void initState() {
    super.initState();
    _selection = widget.selection ?? ImportSelection(b);
    _refresh();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_selection.restored) _selection.restore();
    });
    b.jobRevision.addListener(_scheduleRefresh);
  }

  @override
  void dispose() {
    b.jobRevision.removeListener(_scheduleRefresh);
    _jobsRefreshTimer?.cancel();
    if (widget.selection == null) _selection.dispose();
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    if (_jobsInFlight != null) {
      _jobsRefreshRequested = true;
      return;
    }
    _jobsRefreshTimer?.cancel();
    _jobsRefreshTimer = null;
    _jobsRefreshRequested = false;
    final pending = jobs.list(sessionId: b.sessionId);
    _jobsInFlight = pending;
    setState(() {
      _jobs = pending;
    });
    void finished() {
      _jobsInFlight = null;
      if (mounted && _jobsRefreshRequested) _scheduleRefresh();
    }

    // Observe errors here as well as in FutureBuilder so a failed request
    // releases the in-flight slot and subsequent updates can retry.
    unawaited(
      pending.then<void>(
        (_) => finished(),
        onError: (Object _, StackTrace __) => finished(),
      ),
    );
  }

  void _scheduleRefresh() {
    if (!mounted) return;
    _jobsRefreshRequested = true;
    if (_jobsInFlight != null) return;
    _jobsRefreshTimer ??= Timer(const Duration(milliseconds: 200), _refresh);
  }

  Future<void> _pick() async {
    setState(() => _selecting = true);
    try {
      final files = await openFiles(
        acceptedTypeGroups: [
          const XTypeGroup(
            label: 'Музыка',
            extensions: [
              'mp3',
              'flac',
              'm4a',
              'ogg',
              'opus',
              'wav',
              'aac',
              'aiff',
              'alac',
            ],
            mimeTypes: ['audio/*'],
          ),
        ],
      );
      if (files.isEmpty || !mounted) return;
      await _selection.select(files.map((file) => file.path).toList());
    } catch (e) {
      await b.action(() async {
        throw e;
      });
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([b, _selection]),
    builder: (context, _) {
      // These getters return immutable copies. Capture once per build, not
      // once per visible row (which used to copy the entire batch repeatedly).
      final files = _selection.files;
      final drafts = _selection.drafts;
      final draftTitles = {
        for (final draft in drafts)
          draft.id: draft.fields['title'] ?? draft.filename,
      };
      final inset =
          MediaQuery.sizeOf(context).width < KiyoraMetrics.mobileBreakpoint
          ? KiyoraMetrics.space16
          : KiyoraMetrics.space24;
      return CustomScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(inset),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Добавьте свою музыку',
                    style: Theme.of(context).textTheme.headlineMedium
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: KiyoraMetrics.space12),
                  const Text(
                    'Выберите файлы. Загрузка продолжится, пока приложение открыто; состояние операций сохраняет KIYORA.',
                  ),
                  const SizedBox(height: KiyoraMetrics.space16),
                  if (b.error != null) Text(userErrorMessage(b.error)),
                  if (!canWriteSharedLibrary(b))
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text(sharedLibraryOfflineHint),
                    ),
                  if (_selection.saveError != null) ...[
                    const Text(
                      'Не удалось сохранить черновики на диске. Не закрывайте приложение до повторного сохранения.',
                    ),
                    TextButton(
                      onPressed: b.busy ? null : _selection.saveDrafts,
                      child: const Text('Повторить сохранение'),
                    ),
                  ],
                  Wrap(
                    spacing: KiyoraMetrics.space12,
                    runSpacing: KiyoraMetrics.space8,
                    children: [
                      TextButton.icon(
                        onPressed: b.busy ? null : _selection.restore,
                        icon: const Icon(Icons.refresh),
                        label: Text(
                          _selection.restored
                              ? 'Проверить состояние импорта'
                              : 'Восстановить черновики',
                        ),
                      ),
                      if (b.canCancel)
                        TextButton(
                          onPressed: b.cancel,
                          child: const Text('Отменить ожидание'),
                        ),
                    ],
                  ),
                  if (b.busy) const LinearProgressIndicator(),
                  const SizedBox(height: KiyoraMetrics.space24),
                  FilledButton.icon(
                    onPressed:
                        _selecting ||
                            b.busy ||
                            !_selection.restored ||
                            files.isNotEmpty
                        ? null
                        : _pick,
                    icon: const Icon(Icons.audio_file_outlined),
                    label: const Text('Выбрать файлы'),
                  ),
                  if (_selecting) const LinearProgressIndicator(),
                  if (files.isNotEmpty) ...[
                    const SizedBox(height: KiyoraMetrics.space20),
                    Text('Выбрано файлов: ${files.length}'),
                    const SizedBox(height: KiyoraMetrics.space12),
                    Wrap(
                      spacing: KiyoraMetrics.space12,
                      runSpacing: KiyoraMetrics.space8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        FilledButton(
                          onPressed: canWriteSharedLibrary(b)
                              ? _selection.send
                              : null,
                          child: Text(
                            !_selection.retrying
                                ? 'Отправить как есть'
                                : 'Продолжить отправку',
                          ),
                        ),
                        TextButton(
                          onPressed: b.busy || _selection.retrying
                              ? null
                              : _selection.clear,
                          child: const Text('Отменить выбор'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          SliverList.builder(
            itemCount: files.length,
            itemBuilder: (context, index) {
              final file = files[index];
              return ListTile(
                leading: const Icon(Icons.audio_file_outlined),
                contentPadding: EdgeInsets.symmetric(horizontal: inset),
                title: Text(
                  file.path.split('/').last,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  file.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  tooltip: 'Редактировать перед импортом',
                  onPressed: b.busy || _selection.retrying
                      ? null
                      : () => _selection.prepare(file),
                  icon: const Icon(Icons.edit_outlined),
                ),
              );
            },
          ),
          if (drafts.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(inset),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Подготовленные файлы',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    Text(
                      'Черновики сохраняются на этом устройстве',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
          SliverList.builder(
            itemCount: drafts.length,
            itemBuilder: (context, index) {
              final draft = drafts[index];
              return ImportEditor(
                key: ValueKey(draft.id),
                selection: _selection,
                draft: draft,
              );
            },
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(inset),
              child: Text(
                'Загрузки и операции',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
          ),
          FutureBuilder(
            future: _jobs,
            builder: (context, snapshot) {
              if (snapshot.hasError)
                return SliverToBoxAdapter(
                  child: TextButton(
                    onPressed: _refresh,
                    child: const Text('Повторить загрузку операций'),
                  ),
                );
              final items = snapshot.data;
              if (items == null)
                return const SliverToBoxAdapter(
                  child: LinearProgressIndicator(),
                );
              if (items.isEmpty)
                return const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(KiyoraMetrics.space24),
                    child: Text('Здесь появится прогресс импорта'),
                  ),
                );
              return SliverList.builder(
                itemCount: items.length,
                itemBuilder: (context, i) => _job(items[i], draftTitles),
              );
            },
          ),
        ],
      );
    },
  );
  Widget _job(jobs.Job job, Map<String, String> draftTitles) {
    final needsReview = job.files.any((file) => file.review != null);
    final state = needsReview
        ? 'Проверка дубликатов'
        : switch (job.state) {
            jobs.JobState.running => 'Выполняется',
            jobs.JobState.succeeded => 'Обработка завершена',
            jobs.JobState.failed => 'Ошибка',
            jobs.JobState.cancelled => 'Отменено',
            jobs.JobState.interrupted => 'Прервано',
          };
    return ExpansionTile(
      key: PageStorageKey('import-job:${job.id}'),
      tilePadding: const EdgeInsets.symmetric(
        horizontal: KiyoraMetrics.space16,
      ),
      childrenPadding: const EdgeInsets.only(bottom: KiyoraMetrics.space8),
      title: Text(state),
      subtitle: Text('${job.completed} из ${job.total}'),
      children: [
        if (job.state == jobs.JobState.running)
          LinearProgressIndicator(
            value: job.total == BigInt.zero
                ? null
                : (job.completed.toDouble() / job.total.toDouble()).clamp(0, 1),
          ),
        if (job.error != null)
          ListTile(title: Text(userErrorMessage(job.error))),
        _JobFiles(
          files: job.files,
          buildFile: (file, index) => ListTile(
            leading: Icon(
              file.error != null
                  ? Icons.error_outline
                  : file.review != null
                  ? Icons.copy_outlined
                  : Icons.audio_file_outlined,
            ),
            title: Text(_fileTitle(file, index, draftTitles)),
            subtitle: Text(
              (file.error == null ? null : userErrorMessage(file.error)) ??
                  (file.review != null
                      ? 'Возможный дубликат. Выберите тот же файл снова и откройте редактор (значок карандаша), чтобы подтвердить импорт.'
                      : file.command != null
                      ? commandMessage(file.command!)
                      : 'Ожидаем подтверждения'),
            ),
            onTap: file.review == null || _selecting || b.busy ? null : _pick,
            trailing: file.review == null
                ? null
                : IconButton(
                    tooltip: 'Выбрать файл для проверки дубликата',
                    onPressed: _selecting || b.busy ? null : _pick,
                    icon: const Icon(Icons.file_open_outlined),
                  ),
          ),
        ),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: KiyoraMetrics.space12,
          runSpacing: KiyoraMetrics.space8,
          children: [
            if (job.state == jobs.JobState.running)
              TextButton(
                onPressed: b.busy
                    ? null
                    : () => b.action(() async {
                        await jobs.cancel(
                          sessionId: b.sessionId,
                          jobId: job.id,
                        );
                        _refresh();
                      }),
                child: const Text('Отменить'),
              ),
            if (job.state == jobs.JobState.interrupted ||
                job.state == jobs.JobState.failed)
              TextButton(
                onPressed: b.busy
                    ? null
                    : () => b.action(() async {
                        await jobs.resume(
                          sessionId: b.sessionId,
                          jobId: job.id,
                        );
                        _refresh();
                      }),
                child: const Text('Продолжить'),
              ),
          ],
        ),
      ],
    );
  }

  String _fileTitle(
    jobs.FileResult file,
    int index,
    Map<String, String> draftTitles,
  ) {
    if (file.review?.title.isNotEmpty == true) return file.review!.title;
    return draftTitles[file.operationId] ??
        _selection.filenameFor(file.operationId) ??
        'Файл ${index + 1}';
  }
}

/// ExpansionTile does not mount collapsed children, and each expanded job
/// constructs a bounded page of file rows rather than up to 1000 at once.
class _JobFiles extends StatefulWidget {
  const _JobFiles({required this.files, required this.buildFile});
  final List<jobs.FileResult> files;
  final Widget Function(jobs.FileResult, int) buildFile;

  @override
  State<_JobFiles> createState() => _JobFilesState();
}

class _JobFilesState extends State<_JobFiles> {
  static const _pageSize = 25;
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    final total = widget.files.length;
    if (total == 0) return const SizedBox.shrink();
    final lastPage = (total - 1) ~/ _pageSize;
    final page = _page.clamp(0, lastPage);
    final start = page * _pageSize;
    final end = (start + _pageSize).clamp(0, total);
    return Column(
      children: [
        if (lastPage > 0)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                tooltip: 'Предыдущие файлы',
                onPressed: page == 0
                    ? null
                    : () => setState(() => _page = page - 1),
                icon: const Icon(Icons.chevron_left),
              ),
              Text('${start + 1}–$end из $total'),
              IconButton(
                tooltip: 'Следующие файлы',
                onPressed: page == lastPage
                    ? null
                    : () => setState(() => _page = page + 1),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        for (var index = start; index < end; index++)
          widget.buildFile(widget.files[index], index),
      ],
    );
  }
}
