import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

import '../../core/bridge/generated/api/jobs.dart' as jobs;
import '../../core/notifications/user_error.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/sync_capabilities.dart';
import '../library/track_actions.dart';
import 'import_selection.dart';
import 'import_drop_paths.dart';
import 'import_draft.dart';
import 'import_editor.dart';
import 'import_bulk_editor.dart';

enum _ImportStage { choose, edit }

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
  bool _preparing = false;
  bool _stopPreparing = false;
  bool _submittingAll = false;
  bool _stopSubmitting = false;
  int _submitted = 0;
  int _submissionTotal = 0;
  final List<ImportDraft> _attemptedBatch = [];
  int _preparationErrors = 0;
  bool _hasSubmissionResult = false;
  int _prepared = 0;
  int _preparationTotal = 0;
  _ImportStage _stage = _ImportStage.choose;
  final Set<String> _selectedDraftIds = {};
  late final ImportSelection _selection;
  BackendController get b => widget.backend;
  @override
  void initState() {
    super.initState();
    _selection = widget.selection ?? ImportSelection(b);
    if (_selection.drafts.isNotEmpty) _stage = _ImportStage.edit;
    _refresh();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_selection.restored) unawaited(_restoreDrafts());
    });
    b.jobRevision.addListener(_scheduleRefresh);
  }

  Future<void> _restoreDrafts() async {
    final wasRestored = _selection.restored;
    await _selection.restore();
    if (mounted &&
        !wasRestored &&
        _selection.restored &&
        _selection.drafts.isNotEmpty &&
        _selection.files.isEmpty) {
      setState(() => _stage = _ImportStage.edit);
    }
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

  String? _dropIssue;
  bool get _canSelect =>
      !_selecting &&
      !b.busy &&
      _selection.restored &&
      !_preparing &&
      !_submittingAll &&
      !_selection.retrying;

  Future<void> _pick() => _selectPaths(() async {
    final files = await openFiles(
      acceptedTypeGroups: [
        const XTypeGroup(
          label: 'Музыка',
          extensions: importAudioExtensions,
          mimeTypes: ['audio/*'],
        ),
      ],
    );
    return files.map((file) => file.path).toList();
  });

  Future<void> _drop(DropDoneDetails details) => _selectPaths(
    () => importDropPaths(details.files.map((file) => file.path)),
    desktopDrop: true,
  );

  Future<void> _selectPaths(
    Future<List<String>> Function() collect, {
    bool desktopDrop = false,
  }) async {
    if (!_canSelect) return;
    setState(() {
      _selecting = true;
      _dropIssue = null;
    });
    try {
      final paths = await collect();
      if (!mounted) return;
      if (paths.isEmpty) {
        if (desktopDrop) {
          setState(() => _dropIssue = 'В перетащенных файлах нет музыки.');
        }
        return;
      }
      await _selection.select(paths);
      if (mounted && _selection.files.isNotEmpty) {
        setState(() => _stage = _ImportStage.edit);
        unawaited(_prepareAll());
      }
    } on FormatException catch (e) {
      if (mounted) setState(() => _dropIssue = e.message);
    } catch (e) {
      await b.action(() async {
        throw e;
      });
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  Widget _fileSelector(BuildContext context) {
    final choose = ObsidianButton(
      onPressed: _canSelect ? _pick : null,
      icon: Icons.audio_file_outlined,
      variant: ObsidianButtonVariant.primary,
      label: 'Выбрать файлы',
    );
    if (defaultTargetPlatform != TargetPlatform.linux) return choose;
    return DropTarget(
      enable: _canSelect && ModalRoute.isCurrentOf(context) != false,
      onDragDone: (details) => unawaited(_drop(details)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: KiyoraMetrics.space8,
        children: [
          choose,
          const Text('Или перетащите сюда аудиофайлы или папку.'),
          if (_dropIssue case final issue?) Text(issue),
        ],
      ),
    );
  }

  Future<void> _prepareOne(jobs.ImportFile file) async {
    if (mounted) setState(() => _stage = _ImportStage.edit);
    await _selection.prepare(file);
  }

  Future<void> _prepareAll() async {
    if (_preparing || _selection.retrying || _selection.files.isEmpty) return;
    final pending = _selection.files.toList();
    setState(() {
      _stage = _ImportStage.edit;
      _preparing = true;
      _stopPreparing = false;
      _prepared = 0;
      _preparationErrors = 0;
      _preparationTotal = pending.length;
    });
    try {
      for (final file in pending) {
        if (!mounted || _stopPreparing) break;
        try {
          await _selection.prepare(file);
          // BackendController.operate reports native errors on its notifier
          // and completes normally, so a failed preview need not throw here.
          if (b.error != null) _preparationErrors++;
        } catch (_) {
          // prepare() retains the individual draft and its error. Continue
          // preparing other files unless recovery persistence has failed.
          _preparationErrors++;
        }
        _prepared++;
        if (_prepared % 16 == 0 || _prepared == pending.length) {
          if (mounted) setState(() {});
        }
        if (_selection.saveError != null) break;
      }
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
  }

  Future<void> _bulkEdit(List<ImportDraft> drafts) async {
    final selected = drafts
        .where((draft) => _selectedDraftIds.contains(draft.id) && !draft.locked)
        .toList();
    if (selected.isEmpty) return;
    await showDialog<void>(
      context: context,
      builder: (context) =>
          ImportBulkEditor(selection: _selection, drafts: selected),
    );
  }

  Future<void> _submitAll(
    List<ImportDraft> drafts, {
    bool onlyFailed = false,
  }) async {
    if (_submittingAll || !canWriteSharedLibrary(b)) return;
    final selected = drafts.where(
      (draft) => _selectedDraftIds.contains(draft.id),
    );
    final scope = selected.isEmpty ? drafts : selected;
    final pending = scope.where((draft) {
      if (draft.applied) return false;
      return onlyFailed
          ? draft.locked && draft.submissionError != null
          : !draft.locked && draft.preview != null;
    }).toList();
    if (pending.isEmpty) return;
    setState(() {
      _submittingAll = true;
      _stopSubmitting = false;
      _submitted = 0;
      _submissionTotal = pending.length;
      _attemptedBatch.clear();
      _hasSubmissionResult = true;
    });
    try {
      for (final draft in pending) {
        if (!mounted || _stopSubmitting) break;
        await _selection.submit(draft);
        _submitted++;
        _attemptedBatch.add(draft);
        if (_submitted % 16 == 0 || _submitted == pending.length) {
          if (mounted) setState(() {});
        }
        // Disk recovery failed; stop instead of leaving more uncertain drafts.
        if (_selection.saveError != null) break;
      }
    } finally {
      if (mounted) setState(() => _submittingAll = false);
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
      final hasSelectedEditableDraft = drafts.any(
        (draft) => !draft.locked && _selectedDraftIds.contains(draft.id),
      );
      final selectedDrafts = drafts
          .where((draft) => _selectedDraftIds.contains(draft.id))
          .toList();
      final scopedDrafts = selectedDrafts.isEmpty ? drafts : selectedDrafts;
      final readyToImport = scopedDrafts
          .where(
            (draft) => !draft.locked && draft.preview != null && !draft.applied,
          )
          .length;
      final failedToRetry = scopedDrafts
          .where(
            (draft) =>
                draft.locked && !draft.applied && draft.submissionError != null,
          )
          .length;
      // Delayed native receipts update the counts without restarting the batch.
      final batchConfirmed = _attemptedBatch.where((d) => d.applied).length;
      final batchDuplicates = _attemptedBatch
          .where((d) => !d.applied && d.review != null)
          .length;
      final batchErrors = _attemptedBatch
          .where(
            (d) => !d.applied && d.review == null && d.submissionError != null,
          )
          .length;
      final batchAwaiting =
          _attemptedBatch.length -
          batchConfirmed -
          batchDuplicates -
          batchErrors;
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
                  Text(
                    'Выбор файлов → предпросмотр → метаданные → проверка → импорт',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: KiyoraMetrics.space16),
                  Row(
                    children: [
                      Expanded(
                        child: ObsidianButton(
                          label: '1. Файлы',
                          icon: Icons.folder_open_outlined,
                          variant: _stage == _ImportStage.choose
                              ? ObsidianButtonVariant.primary
                              : ObsidianButtonVariant.secondary,
                          onPressed: () =>
                              setState(() => _stage = _ImportStage.choose),
                        ),
                      ),
                      const SizedBox(width: KiyoraMetrics.space8),
                      Expanded(
                        child: ObsidianButton(
                          label: '2. Подготовка',
                          icon: Icons.tune_outlined,
                          variant: _stage == _ImportStage.edit
                              ? ObsidianButtonVariant.primary
                              : ObsidianButtonVariant.secondary,
                          onPressed: () =>
                              setState(() => _stage = _ImportStage.edit),
                        ),
                      ),
                    ],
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
                    ObsidianButton(
                      onPressed: b.busy ? null : _selection.saveDrafts,
                      label: 'Повторить сохранение',
                      icon: Icons.save_outlined,
                    ),
                  ],
                  Wrap(
                    spacing: KiyoraMetrics.space12,
                    runSpacing: KiyoraMetrics.space8,
                    children: [
                      ObsidianButton(
                        onPressed: b.busy ? null : _restoreDrafts,
                        icon: Icons.refresh,
                        label: _selection.restored
                            ? 'Проверить состояние импорта'
                            : 'Восстановить черновики',
                      ),
                      if (b.canCancel)
                        ObsidianButton(
                          onPressed: b.cancel,
                          label: 'Отменить ожидание',
                          icon: Icons.close_outlined,
                          variant: ObsidianButtonVariant.subtle,
                        ),
                    ],
                  ),
                  if (b.busy) const LinearProgressIndicator(),
                  const SizedBox(height: KiyoraMetrics.space24),
                  _fileSelector(context),
                  if (_selecting) const LinearProgressIndicator(),
                  if (_preparing) ...[
                    const SizedBox(height: KiyoraMetrics.space12),
                    Text('Чтение метаданных: $_prepared из $_preparationTotal'),
                    LinearProgressIndicator(
                      value: _preparationTotal == 0
                          ? null
                          : _prepared / _preparationTotal,
                    ),
                    ObsidianButton(
                      label: 'Остановить подготовку',
                      icon: Icons.stop_circle_outlined,
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: () => _stopPreparing = true,
                    ),
                  ],
                  if (!_preparing && _preparationErrors > 0)
                    Text(
                      'Не удалось подготовить файлов: $_preparationErrors. Ошибки указаны у соответствующих композиций.',
                    ),
                  if (_submittingAll) ...[
                    const SizedBox(height: KiyoraMetrics.space12),
                    Text(
                      'Обработано попыток: $_submitted из $_submissionTotal',
                    ),
                    LinearProgressIndicator(
                      value: _submissionTotal == 0
                          ? null
                          : _submitted / _submissionTotal,
                    ),
                    ObsidianButton(
                      label: 'Остановить следующие операции',
                      icon: Icons.stop_circle_outlined,
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: () => _stopSubmitting = true,
                    ),
                  ],
                  if (_hasSubmissionResult && !_submittingAll) ...[
                    const SizedBox(height: KiyoraMetrics.space12),
                    Text(
                      'Результат пакетной операции: подтверждено $batchConfirmed; дубликатов $batchDuplicates; ожидают подтверждения $batchAwaiting; ошибок $batchErrors; не отправлено ${_submissionTotal - _submitted}.',
                    ),
                    if (batchAwaiting > 0)
                      const Text(
                        'Ожидающие операции проверяются по их идентификаторам при восстановлении черновиков.',
                      ),
                  ],
                  if (files.isNotEmpty) ...[
                    const SizedBox(height: KiyoraMetrics.space20),
                    Text('Выбрано файлов: ${files.length}'),
                    const SizedBox(height: KiyoraMetrics.space12),
                    Wrap(
                      spacing: KiyoraMetrics.space12,
                      runSpacing: KiyoraMetrics.space8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (_selection.retrying)
                          ObsidianButton(
                            label: 'Продолжить отправку',
                            onPressed: canWriteSharedLibrary(b)
                                ? _selection.send
                                : null,
                            icon: Icons.upload_file_outlined,
                          ),
                        if (!_selection.retrying)
                          ObsidianButton(
                            label: 'Быстрый импорт без редактирования',
                            icon: Icons.fast_forward_outlined,
                            onPressed:
                                b.busy ||
                                    _preparing ||
                                    _submittingAll ||
                                    !canWriteSharedLibrary(b)
                                ? null
                                : _selection.send,
                          ),
                        ObsidianButton(
                          label: 'Подготовить метаданные',
                          icon: Icons.tune_outlined,
                          variant: ObsidianButtonVariant.primary,
                          onPressed: b.busy || _preparing ? null : _prepareAll,
                        ),
                        ObsidianButton(
                          label: 'Отменить выбор',
                          variant: ObsidianButtonVariant.subtle,
                          onPressed: b.busy || _selection.retrying
                              ? null
                              : _selection.clear,
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_stage == _ImportStage.choose || _preparing)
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
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      KiyoraIconButton(
                        tooltip: 'Исключить файл',
                        onPressed: b.busy
                            ? null
                            : () => _selection.excludeFile(file),
                        icon: Icons.close_outlined,
                      ),
                      KiyoraIconButton(
                        tooltip: 'Редактировать перед импортом',
                        onPressed: b.busy || _selection.retrying
                            ? null
                            : () => _prepareOne(file),
                        icon: Icons.edit_outlined,
                      ),
                    ],
                  ),
                );
              },
            ),
          if (drafts.isNotEmpty && _stage == _ImportStage.edit)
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
                    if (selectedDrafts.isNotEmpty)
                      Text(
                        'Выделено: ${selectedDrafts.length}. Импорт затронет только выбранные композиции.',
                      ),
                    const SizedBox(height: KiyoraMetrics.space12),
                    Row(
                      children: [
                        Expanded(
                          child: ObsidianButton(
                            label: 'Выбрать доступные',
                            icon: Icons.done_all_outlined,
                            onPressed: () => setState(() {
                              _selectedDraftIds.addAll(
                                drafts
                                    .where((draft) => !draft.locked)
                                    .map((draft) => draft.id),
                              );
                            }),
                          ),
                        ),
                        const SizedBox(width: KiyoraMetrics.space8),
                        Expanded(
                          child: ObsidianButton(
                            label: 'Изменить выбранные',
                            icon: Icons.edit_note_outlined,
                            variant: ObsidianButtonVariant.primary,
                            onPressed: !hasSelectedEditableDraft || b.busy
                                ? null
                                : () => _bulkEdit(drafts),
                          ),
                        ),
                      ],
                    ),
                    if (selectedDrafts.isNotEmpty) ...[
                      const SizedBox(height: KiyoraMetrics.space8),
                      ObsidianButton(
                        label: 'Снять выделение',
                        icon: Icons.deselect_outlined,
                        variant: ObsidianButtonVariant.subtle,
                        onPressed: _submittingAll
                            ? null
                            : () => setState(_selectedDraftIds.clear),
                      ),
                    ],
                    const SizedBox(height: KiyoraMetrics.space12),
                    ObsidianButton(
                      label: selectedDrafts.isEmpty
                          ? 'Импортировать все подготовленные ($readyToImport)'
                          : 'Импортировать выбранные ($readyToImport)',
                      icon: Icons.cloud_upload_outlined,
                      variant: ObsidianButtonVariant.primary,
                      onPressed:
                          b.busy ||
                              _preparing ||
                              _submittingAll ||
                              readyToImport == 0 ||
                              !canWriteSharedLibrary(b)
                          ? null
                          : () => _submitAll(drafts),
                    ),
                    if (failedToRetry > 0) ...[
                      const SizedBox(height: KiyoraMetrics.space8),
                      ObsidianButton(
                        label: 'Повторить ошибки ($failedToRetry)',
                        icon: Icons.refresh_outlined,
                        variant: ObsidianButtonVariant.secondary,
                        onPressed:
                            b.busy ||
                                _preparing ||
                                _submittingAll ||
                                !canWriteSharedLibrary(b)
                            ? null
                            : () => _submitAll(drafts, onlyFailed: true),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          if (_stage == _ImportStage.edit)
            SliverList.builder(
              itemCount: drafts.length,
              itemBuilder: (context, index) {
                final draft = drafts[index];
                return ImportEditor(
                  key: ValueKey(draft.id),
                  selection: _selection,
                  draft: draft,
                  selected: _selectedDraftIds.contains(draft.id),
                  onSelected: draft.locked || _submittingAll
                      ? null
                      : (selected) => setState(() {
                          if (selected) {
                            _selectedDraftIds.add(draft.id);
                          } else {
                            _selectedDraftIds.remove(draft.id);
                          }
                        }),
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
                  child: ObsidianButton(
                    label: 'Повторить загрузку операций',
                    variant: ObsidianButtonVariant.subtle,
                    onPressed: _refresh,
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
                : KiyoraIconButton(
                    tooltip: 'Выбрать файл для проверки дубликата',
                    onPressed: _selecting || b.busy ? null : _pick,
                    icon: Icons.file_open_outlined,
                  ),
          ),
        ),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: KiyoraMetrics.space12,
          runSpacing: KiyoraMetrics.space8,
          children: [
            if (job.state == jobs.JobState.running)
              ObsidianButton(
                onPressed: b.busy
                    ? null
                    : () => b.action(() async {
                        await jobs.cancel(
                          sessionId: b.sessionId,
                          jobId: job.id,
                        );
                        _refresh();
                      }),
                label: 'Отменить',
                icon: Icons.stop_circle_outlined,
                variant: ObsidianButtonVariant.subtle,
              ),
            if (job.state == jobs.JobState.interrupted ||
                job.state == jobs.JobState.failed)
              ObsidianButton(
                onPressed: b.busy
                    ? null
                    : () => b.action(() async {
                        await jobs.resume(
                          sessionId: b.sessionId,
                          jobId: job.id,
                        );
                        _refresh();
                      }),
                label: 'Повторить неудачные',
                icon: Icons.refresh_outlined,
                variant: ObsidianButtonVariant.primary,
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
              KiyoraIconButton(
                tooltip: 'Предыдущие файлы',
                onPressed: page == 0
                    ? null
                    : () => setState(() => _page = page - 1),
                icon: Icons.chevron_left,
              ),
              Text('${start + 1}–$end из $total'),
              KiyoraIconButton(
                tooltip: 'Следующие файлы',
                onPressed: page == lastPage
                    ? null
                    : () => setState(() => _page = page + 1),
                icon: Icons.chevron_right,
              ),
            ],
          ),
        for (var index = start; index < end; index++)
          widget.buildFile(widget.files[index], index),
      ],
    );
  }
}
