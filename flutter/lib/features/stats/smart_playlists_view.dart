import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme/kiyora_theme.dart';
import 'smart_playlist_definitions_store.dart';

@immutable
class SmartPlaylistRulesUi {
  const SmartPlaylistRulesUi({
    this.genre,
    this.artist,
    this.minDurationMs,
    this.maxDurationMs,
    this.minPlays,
    this.lastListenedSinceMs,
    this.favoriteSet,
    this.offlineOnly = false,
  });

  final String? genre, artist, favoriteSet;
  final int? minDurationMs, maxDurationMs, minPlays, lastListenedSinceMs;
  final bool offlineOnly;
}

@immutable
class SmartPlaylistTrackUi {
  const SmartPlaylistTrackUi({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
  });

  final String id, title, artist, album;
  final int durationMs;
}

@immutable
class SmartPlaylistPageUi {
  const SmartPlaylistPageUi({
    required this.tracks,
    this.nextOffset,
    this.playHistoryBounded = false,
    this.scanLimitReached = false,
  });

  final List<SmartPlaylistTrackUi> tracks;
  final int? nextOffset;
  final bool playHistoryBounded, scanLimitReached;
}

class SmartPlaylistPlaybackException implements Exception {
  const SmartPlaylistPlaybackException(this.message);
  final String message;
}

/// Scan raw cursors, including empty matching pages. Never install a partial
/// queue when the backend cannot prove the end of the collection.
Future<List<String>> collectSmartPlaylistIds(
  Future<SmartPlaylistPageUi> Function(int offset, int limit) load,
  bool Function() current,
) async {
  const limit = 256;
  const maxOffset = 100000;
  final ids = <String>{};
  var offset = 0;
  while (true) {
    if (!current())
      throw const SmartPlaylistPlaybackException(
        'Коллекция изменилась. Повторите запуск.',
      );
    // At the boundary use a one-row probe to distinguish exactly 100k
    // catalogue rows from an unscannable tail.
    final size = (maxOffset - offset).clamp(1, limit).toInt();
    final page = await load(offset, size).timeout(const Duration(seconds: 30));
    if (!current())
      throw const SmartPlaylistPlaybackException(
        'Коллекция изменилась. Повторите запуск.',
      );
    final next = page.nextOffset;
    if (page.tracks.length > size || (next != null && next != offset + size)) {
      throw const SmartPlaylistPlaybackException(
        'Не удалось проверить всю коллекцию.',
      );
    }
    if (page.scanLimitReached || (next != null && next > maxOffset)) {
      throw const SmartPlaylistPlaybackException(
        'Предел сканирования: 100 000 треков медиатеки. Полный состав неизвестен, очередь не изменена.',
      );
    }
    for (final track in page.tracks) {
      if (!ids.add(track.id)) {
        throw const SmartPlaylistPlaybackException(
          'Коллекция изменилась во время поиска. Повторите запуск.',
        );
      }
    }
    if (ids.length > maxOffset) {
      throw const SmartPlaylistPlaybackException(
        'Предел очереди: 100 000 треков. Очередь не изменена.',
      );
    }
    if (next == null) return ids.toList();
    offset = next;
  }
}

/// Pure presentation: the parent supplies an authorized, session-bound loader.
class SmartPlaylistsView extends StatefulWidget {
  const SmartPlaylistsView({
    super.key,
    required this.sessionKey,
    required this.load,
    this.onTrackTap,
    this.onPlayCollection,
    this.definitions,
  });

  final String sessionKey;
  final Future<SmartPlaylistPageUi> Function(
    SmartPlaylistRulesUi rules,
    int offset,
    int limit,
  )
  load;
  final ValueChanged<String>? onTrackTap;
  final Future<int> Function(
    SmartPlaylistRulesUi rules,
    bool shuffle,
    bool Function() current,
    VoidCallback installing,
  )?
  onPlayCollection;
  final SmartPlaylistDefinitionsStore? definitions;

  @override
  State<SmartPlaylistsView> createState() => _SmartPlaylistsViewState();
}

class _SmartPlaylistsViewState extends State<SmartPlaylistsView> {
  static const _pageSize = 128;
  static const _maxOffset = 100000;
  final _form = GlobalKey<FormState>();
  final _genre = TextEditingController();
  final _artist = TextEditingController();
  final _minDuration = TextEditingController();
  final _maxDuration = TextEditingController();
  final _plays = TextEditingController();
  final _favorite = TextEditingController();
  int _days = 0;
  bool _offline = false;
  bool _dirty = false;
  bool _loading = false;
  bool _failed = false;
  bool _bounded = false;
  bool _capped = false;
  int _epoch = 0;
  int? _next;
  int _retryOffset = 0;
  SmartPlaylistRulesUi? _applied;
  final _tracks = <SmartPlaylistTrackUi>[];
  final _seen = <String>{};
  List<SmartPlaylistDefinition> _definitions = [];
  String? _selectedDefinition;
  bool _definitionsBusy = false;
  bool _definitionsFailed = false;
  int _definitionsEpoch = 0;
  int _playEpoch = 0;
  bool _preparing = false;
  bool _installing = false;
  String? _playMessage;

  void _cancelPlaybackPreparation() {
    _playEpoch++;
    _preparing = false;
    _installing = false;
    _playMessage = null;
  }

  Future<void> _playCollection(bool shuffle) async {
    final play = widget.onPlayCollection;
    final rules = _applied;
    if (play == null || rules == null || _dirty || _preparing) return;
    final epoch = ++_playEpoch;
    final session = widget.sessionKey;
    bool current() =>
        mounted && epoch == _playEpoch && session == widget.sessionKey;
    setState(() {
      _preparing = true;
      _playMessage = null;
    });
    try {
      final count = await play(rules, shuffle, current, () {
        if (current()) setState(() => _installing = true);
      });
      if (!current()) return;
      setState(
        () => _playMessage = count == 0
            ? 'Подходящих треков нет. Очередь не изменена.'
            : 'Запущена коллекция: $count треков.',
      );
    } catch (error) {
      if (!current()) return;
      setState(
        () => _playMessage = error is SmartPlaylistPlaybackException
            ? error.message
            : 'Не удалось подготовить коллекцию. Повторите попытку.',
      );
    } finally {
      if (current())
        setState(() {
          _preparing = false;
          _installing = false;
        });
    }
  }

  @override
  void initState() {
    super.initState();
    _start(const SmartPlaylistRulesUi());
    _readDefinitions();
  }

  @override
  void didUpdateWidget(covariant SmartPlaylistsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionKey != widget.sessionKey ||
        oldWidget.definitions?.storageKey != widget.definitions?.storageKey) {
      _clearFields();
      _start(const SmartPlaylistRulesUi());
    }
    if (oldWidget.sessionKey != widget.sessionKey ||
        oldWidget.definitions?.storageKey != widget.definitions?.storageKey) {
      _definitionsEpoch++;
      _definitions = [];
      _selectedDefinition = null;
      _definitionsBusy = false;
      _definitionsFailed = false;
      _readDefinitions();
    }
  }

  @override
  void dispose() {
    _playEpoch++;
    _epoch++;
    _definitionsEpoch++;
    for (final controller in [
      _genre,
      _artist,
      _minDuration,
      _maxDuration,
      _plays,
      _favorite,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _clearFields() {
    _selectedDefinition = null;
    for (final controller in [
      _genre,
      _artist,
      _minDuration,
      _maxDuration,
      _plays,
      _favorite,
    ]) {
      controller.clear();
    }
    _days = 0;
    _offline = false;
  }

  void _edited() {
    setState(() {
      _cancelPlaybackPreparation();
      _epoch++;
      _dirty = true;
      _loading = false;
      _failed = false;
      _next = null;
      _tracks.clear();
      _seen.clear();
      _bounded = false;
      _capped = false;
    });
  }

  String? _optional(String value) => value.trim().isEmpty ? null : value.trim();
  int? _number(TextEditingController controller) =>
      int.tryParse(controller.text.trim());

  String? _validateNumber(String? value, {required int max}) {
    final text = value?.trim() ?? '';
    if (text.isEmpty) return null;
    final number = int.tryParse(text);
    if (number == null || number < 0 || number > max) {
      return 'Введите целое число от 0 до $max';
    }
    return null;
  }

  String? _validateText(String? value) =>
      (value?.trim().length ?? 0) > 128 ? 'Не более 128 символов' : null;

  void _apply() {
    if (!_form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => _start(_currentRules()));
  }

  SmartPlaylistRulesUi _currentRules() => SmartPlaylistRulesUi(
    genre: _optional(_genre.text),
    artist: _optional(_artist.text),
    minDurationMs: _number(_minDuration) == null
        ? null
        : _number(_minDuration)! * 1000,
    maxDurationMs: _number(_maxDuration) == null
        ? null
        : _number(_maxDuration)! * 1000,
    minPlays: _number(_plays),
    lastListenedSinceMs: _days == 0
        ? null
        : DateTime.now().subtract(Duration(days: _days)).millisecondsSinceEpoch,
    favoriteSet: _optional(_favorite.text),
    offlineOnly: _offline,
  );

  bool _currentStore(int epoch, String session, String key) =>
      mounted &&
      epoch == _definitionsEpoch &&
      session == widget.sessionKey &&
      key == widget.definitions?.storageKey;

  void _readDefinitions() {
    final store = widget.definitions;
    if (store == null) return;
    unawaited(_changeDefinitions(store, store.read));
  }

  Future<void> _changeDefinitions(
    SmartPlaylistDefinitionsStore store,
    Future<List<SmartPlaylistDefinition>> Function() action,
  ) async {
    if (_definitionsBusy) return;
    final epoch = ++_definitionsEpoch;
    final session = widget.sessionKey;
    final key = store.storageKey;
    setState(() {
      _definitionsBusy = true;
      _definitionsFailed = false;
    });
    try {
      final definitions = await action();
      if (!_currentStore(epoch, session, key)) return;
      setState(() {
        _definitions = definitions;
        if (!definitions.any((d) => d.id == _selectedDefinition))
          _selectedDefinition = null;
      });
    } catch (_) {
      if (_currentStore(epoch, session, key))
        setState(() => _definitionsFailed = true);
    } finally {
      if (_currentStore(epoch, session, key))
        setState(() => _definitionsBusy = false);
    }
  }

  SmartPlaylistDefinition _draftDefinition(String name) {
    final rules = _currentRules();
    return SmartPlaylistDefinition(
      id: '',
      name: name,
      genre: rules.genre,
      artist: rules.artist,
      minDurationMs: rules.minDurationMs,
      maxDurationMs: rules.maxDurationMs,
      minPlays: rules.minPlays,
      lastListenedDays: _days,
      favoriteSet: rules.favoriteSet,
      offlineOnly: rules.offlineOnly,
    );
  }

  Future<String?> _askName(String title, {String initial = ''}) async {
    final form = GlobalKey<FormState>();
    var name = initial;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Form(
          key: form,
          child: TextFormField(
            initialValue: initial,
            autofocus: true,
            maxLength: 80,
            decoration: const InputDecoration(labelText: 'Название плейлиста'),
            onChanged: (value) => name = value,
            validator: (value) =>
                (value ?? '').trim().isEmpty ? 'Введите название' : null,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate())
                Navigator.pop(context, name.trim());
            },
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
  }

  Future<void> _saveDefinition({SmartPlaylistDefinition? existing}) async {
    final store = widget.definitions;
    if (store == null ||
        _definitionsBusy ||
        _definitionsFailed ||
        !_form.currentState!.validate())
      return;
    final epoch = _definitionsEpoch;
    final session = widget.sessionKey;
    final draft = _draftDefinition(existing?.name ?? '');
    final name = existing?.name ?? await _askName('Сохранить текущие правила');
    if (name == null || !_currentStore(epoch, session, store.storageKey))
      return;
    final value = draft.withIdentity(existing?.id ?? '', name);
    await _changeDefinitions(
      store,
      () => existing == null
          ? store.create(value)
          : store.update(existing.id, value),
    );
  }

  Future<void> _renameDefinition(SmartPlaylistDefinition definition) async {
    final store = widget.definitions;
    if (store == null || _definitionsBusy || _definitionsFailed) return;
    final epoch = _definitionsEpoch;
    final session = widget.sessionKey;
    final name = await _askName(
      'Переименовать плейлист',
      initial: definition.name,
    );
    if (name == null || !_currentStore(epoch, session, store.storageKey))
      return;
    await _changeDefinitions(store, () => store.rename(definition.id, name));
  }

  Future<void> _deleteDefinition(SmartPlaylistDefinition definition) async {
    final store = widget.definitions;
    if (store == null || _definitionsBusy || _definitionsFailed) return;
    final epoch = _definitionsEpoch;
    final session = widget.sessionKey;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Удалить умный плейлист?'),
        content: Text(
          '«${definition.name}» будет удалён только с этого устройства. Треки останутся.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_currentStore(epoch, session, store.storageKey))
      return;
    await _changeDefinitions(store, () => store.delete(definition.id));
  }

  void _openDefinition(SmartPlaylistDefinition d) {
    FocusScope.of(context).unfocus();
    setState(() {
      _selectedDefinition = d.id;
      _genre.text = d.genre ?? '';
      _artist.text = d.artist ?? '';
      _minDuration.text = d.minDurationMs == null
          ? ''
          : '${d.minDurationMs! ~/ 1000}';
      _maxDuration.text = d.maxDurationMs == null
          ? ''
          : '${d.maxDurationMs! ~/ 1000}';
      _plays.text = d.minPlays?.toString() ?? '';
      _favorite.text = d.favoriteSet ?? '';
      _days = d.lastListenedDays;
      _offline = d.offlineOnly;
      _start(_currentRules());
    });
  }

  void _start(SmartPlaylistRulesUi rules) {
    _cancelPlaybackPreparation();
    _epoch++;
    _applied = rules;
    _dirty = false;
    _tracks.clear();
    _seen.clear();
    _next = null;
    _bounded = false;
    _capped = false;
    _fetch(0);
  }

  void _fetch(int offset) {
    final epoch = ++_epoch;
    final session = widget.sessionKey;
    final rules = _applied!;
    final load = widget.load;
    _loading = true;
    _failed = false;
    _retryOffset = offset;
    unawaited(() async {
      try {
        final page = await load(
          rules,
          offset,
          _pageSize,
        ).timeout(const Duration(seconds: 30));
        if (!mounted || epoch != _epoch || session != widget.sessionKey) return;
        final next = page.nextOffset;
        if (page.tracks.length > _pageSize ||
            (next != null && next <= offset)) {
          throw StateError('Invalid smart playlist page');
        }
        setState(() {
          _tracks.addAll(page.tracks.where((track) => _seen.add(track.id)));
          _bounded = _bounded || page.playHistoryBounded;
          _capped =
              _capped ||
              page.scanLimitReached ||
              (next != null && next > _maxOffset);
          _next = _capped ? null : next;
          _loading = false;
        });
      } catch (_) {
        if (!mounted || epoch != _epoch || session != widget.sessionKey) return;
        setState(() {
          _loading = false;
          _failed = true;
        });
      }
    }());
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    bool numeric = false,
    String? Function(String?)? validator,
  }) => TextFormField(
    controller: controller,
    decoration: InputDecoration(labelText: label),
    keyboardType: numeric ? TextInputType.number : TextInputType.text,
    textInputAction: TextInputAction.next,
    validator: validator ?? _validateText,
    onChanged: (_) => _edited(),
  );

  String _duration(int ms) {
    if (ms <= 0) return '—';
    final seconds = ms ~/ 1000;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  Widget _savedSection() {
    final theme = Theme.of(context);
    final selected = _definitions
        .where((d) => d.id == _selectedDefinition)
        .firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(
            'Сохранённые коллекции',
            style: theme.textTheme.titleLarge,
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Правила сохраняются на этом устройстве. При открытии коллекции треки подбираются заново.',
        ),
        if (_definitionsBusy) ...[
          const SizedBox(height: 8),
          if (!MediaQuery.disableAnimationsOf(context))
            const LinearProgressIndicator(),
          const Text('Загружаем коллекции…'),
        ],
        if (_definitionsFailed) ...[
          Semantics(
            liveRegion: true,
            child: Text(
              'Не удалось прочитать или сохранить коллекции. Существующий файл не изменён без подтверждения записи.',
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _definitionsBusy ? null : _readDefinitions,
              child: const Text('Повторить загрузку коллекций'),
            ),
          ),
        ],
        if (_definitions.isEmpty && !_definitionsBusy && !_definitionsFailed)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('Нет сохранённых коллекций.'),
          ),
        for (final definition in _definitions)
          ListTile(
            contentPadding: EdgeInsets.zero,
            selected: definition.id == _selectedDefinition,
            leading: const Icon(Icons.auto_awesome_outlined),
            title: Text(
              definition.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              definition.id == _selectedDefinition
                  ? 'Открытая коллекция'
                  : 'Открыть и обновить подборку',
            ),
            onTap: _definitionsBusy ? null : () => _openDefinition(definition),
            trailing: PopupMenuButton<String>(
              tooltip: 'Действия: ${definition.name}',
              enabled: !_definitionsBusy && !_definitionsFailed,
              onSelected: (action) {
                if (action == 'rename')
                  unawaited(_renameDefinition(definition));
                if (action == 'delete')
                  unawaited(_deleteDefinition(definition));
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'rename', child: Text('Переименовать')),
                PopupMenuItem(value: 'delete', child: Text('Удалить')),
              ],
            ),
          ),
        if (selected != null) Text('Открыта: ${selected.name}'),
        if (_definitions.length >= SmartPlaylistDefinitionsStore.maxDefinitions)
          const Text('Достигнут предел: 50 коллекций на профиль.'),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= KiyoraMetrics.mobileBreakpoint;
        final padding = wide ? KiyoraMetrics.space24 : KiyoraMetrics.space16;
        final width = constraints.maxWidth - padding * 2;
        final fieldWidth = wide ? (width - KiyoraMetrics.space12) / 2 : width;
        Widget field(Widget child) => SizedBox(width: fieldWidth, child: child);
        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: EdgeInsetsDirectional.fromSTEB(
                padding,
                padding,
                padding,
                KiyoraMetrics.space16,
              ),
              sliver: SliverToBoxAdapter(
                child: Form(
                  key: _form,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          'Умные плейлисты',
                          style: theme.textTheme.headlineSmall,
                        ),
                      ),
                      const SizedBox(height: KiyoraMetrics.space8),
                      Text(
                        'Подберите треки по правилам. Все условия применяются одновременно.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                      const SizedBox(height: KiyoraMetrics.space24),
                      if (widget.definitions != null) ...[
                        _savedSection(),
                        const SizedBox(height: KiyoraMetrics.space24),
                      ],
                      Wrap(
                        spacing: KiyoraMetrics.space12,
                        runSpacing: KiyoraMetrics.space12,
                        children: [
                          field(_field('Жанр', _genre)),
                          field(_field('Исполнитель', _artist)),
                          field(
                            _field(
                              'Длительность от (сек)',
                              _minDuration,
                              numeric: true,
                              validator: (v) => _validateNumber(v, max: 86400),
                            ),
                          ),
                          field(
                            _field(
                              'Длительность до (сек)',
                              _maxDuration,
                              numeric: true,
                              validator: (v) {
                                final error = _validateNumber(v, max: 86400);
                                if (error != null) return error;
                                final min = _number(_minDuration);
                                final max = _number(_maxDuration);
                                return min != null && max != null && min > max
                                    ? 'Максимум меньше минимума'
                                    : null;
                              },
                            ),
                          ),
                          field(
                            _field(
                              'Минимум прослушиваний',
                              _plays,
                              numeric: true,
                              validator: (v) =>
                                  _validateNumber(v, max: 1000000000),
                            ),
                          ),
                          field(
                            DropdownButtonFormField<int>(
                              initialValue: _days,
                              key: ValueKey('smart-days-$_days'),
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'Последнее прослушивание',
                              ),
                              items: const [
                                DropdownMenuItem(
                                  value: 0,
                                  child: Text('Любое время'),
                                ),
                                DropdownMenuItem(
                                  value: 7,
                                  child: Text('За 7 дней'),
                                ),
                                DropdownMenuItem(
                                  value: 30,
                                  child: Text('За 30 дней'),
                                ),
                                DropdownMenuItem(
                                  value: 365,
                                  child: Text('За год'),
                                ),
                              ],
                              onChanged: (value) {
                                if (value == null) return;
                                _days = value;
                                _edited();
                              },
                            ),
                          ),
                          field(
                            _field('Название списка избранного', _favorite),
                          ),
                          field(
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('Только скачанные'),
                              value: _offline,
                              onChanged: (value) {
                                _offline = value;
                                _edited();
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: KiyoraMetrics.space12),
                      Text(
                        'Дата добавления недоступна: хранилище не содержит надёжной даты добавления трека.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                      const SizedBox(height: KiyoraMetrics.space16),
                      Wrap(
                        spacing: KiyoraMetrics.space12,
                        runSpacing: KiyoraMetrics.space8,
                        children: [
                          FilledButton(
                            onPressed: _apply,
                            child: const Text('Применить'),
                          ),
                          OutlinedButton(
                            onPressed: () {
                              setState(() {
                                _clearFields();
                                _form.currentState?.reset();
                                _start(const SmartPlaylistRulesUi());
                              });
                            },
                            child: const Text('Сбросить'),
                          ),
                          if (widget.definitions != null) ...[
                            OutlinedButton.icon(
                              onPressed:
                                  _definitionsBusy ||
                                      _definitionsFailed ||
                                      _definitions.length >=
                                          SmartPlaylistDefinitionsStore
                                              .maxDefinitions
                                  ? null
                                  : () => _saveDefinition(),
                              icon: const Icon(Icons.save_outlined),
                              label: const Text('Сохранить текущие правила'),
                            ),
                            if (_selectedDefinition != null)
                              OutlinedButton(
                                onPressed:
                                    _definitionsBusy || _definitionsFailed
                                    ? null
                                    : () => _saveDefinition(
                                        existing: _definitions.firstWhere(
                                          (d) => d.id == _selectedDefinition,
                                        ),
                                      ),
                                child: const Text('Обновить правила коллекции'),
                              ),
                          ],
                        ],
                      ),
                      const SizedBox(height: KiyoraMetrics.space24),
                      Semantics(
                        header: true,
                        child: Text(
                          'Результаты',
                          style: theme.textTheme.titleLarge,
                        ),
                      ),
                      if (widget.onPlayCollection != null) ...[
                        const SizedBox(height: KiyoraMetrics.space12),
                        Wrap(
                          spacing: KiyoraMetrics.space8,
                          runSpacing: KiyoraMetrics.space8,
                          children: [
                            FilledButton.icon(
                              onPressed: _dirty || _preparing
                                  ? null
                                  : () => _playCollection(false),
                              icon: const Icon(Icons.play_arrow),
                              label: const Text('Слушать всё'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _dirty || _preparing
                                  ? null
                                  : () => _playCollection(true),
                              icon: const Icon(Icons.shuffle),
                              label: const Text('Перемешать'),
                            ),
                            if (_preparing && !_installing)
                              TextButton(
                                onPressed: () {
                                  if (!_installing)
                                    setState(_cancelPlaybackPreparation);
                                },
                                child: const Text('Отмена'),
                              ),
                          ],
                        ),
                        const SizedBox(height: KiyoraMetrics.space8),
                        Text(
                          'Поиск по всей медиатеке (до 100 000 исходных треков). Перемешивание меняет порядок этой очереди; глобальный режим сохраняется.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.secondary,
                          ),
                        ),
                        if (_preparing) ...[
                          const SizedBox(height: KiyoraMetrics.space8),
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _installing
                                  ? 'Запускаем очередь…'
                                  : 'Подготавливаем всю коллекцию…',
                            ),
                          ),
                          if (!MediaQuery.disableAnimationsOf(context))
                            const LinearProgressIndicator(),
                        ],
                        if (_playMessage case final message?)
                          Semantics(liveRegion: true, child: Text(message)),
                      ],
                      if (_bounded) ...[
                        const SizedBox(height: KiyoraMetrics.space8),
                        Text(
                          'Правила прослушиваний учитывают ограниченную историю (до 1000 треков).',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.secondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            SliverPadding(
              padding: EdgeInsetsDirectional.symmetric(horizontal: padding),
              sliver: SliverList.builder(
                itemCount: _tracks.length,
                itemBuilder: (context, index) {
                  final track = _tracks[index];
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.music_note),
                    title: Text(
                      track.title.isEmpty ? 'Без названия' : track.title,
                    ),
                    subtitle: Text(
                      [
                        track.artist,
                        track.album,
                      ].where((value) => value.isNotEmpty).join(' · '),
                    ),
                    trailing: Text(_duration(track.durationMs)),
                    onTap: widget.onTrackTap == null
                        ? null
                        : () {
                            setState(_cancelPlaybackPreparation);
                            widget.onTrackTap!(track.id);
                          },
                  );
                },
              ),
            ),
            SliverPadding(
              padding: EdgeInsetsDirectional.fromSTEB(
                padding,
                KiyoraMetrics.space12,
                padding,
                KiyoraMetrics.space24,
              ),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_dirty)
                      const Text('Примените изменённые условия для поиска.')
                    else if (_loading)
                      Semantics(
                        liveRegion: true,
                        label: 'Поиск треков',
                        child: const LinearProgressIndicator(),
                      )
                    else if (_failed) ...[
                      Semantics(
                        liveRegion: true,
                        child: const Text('Не удалось загрузить треки.'),
                      ),
                      TextButton(
                        onPressed: () => setState(() => _fetch(_retryOffset)),
                        child: const Text('Повторить'),
                      ),
                    ] else ...[
                      if (_tracks.isEmpty)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _next != null
                                ? 'На этой странице совпадений нет. Можно продолжить поиск.'
                                : _capped
                                ? 'В пределах проверенной части совпадений нет.'
                                : 'Подходящих треков нет.',
                          ),
                        ),
                      if (_capped)
                        const Text(
                          'Достигнут предел сканирования. Результаты могут быть неполными.',
                        ),
                      if (_next != null)
                        OutlinedButton(
                          onPressed: () => setState(() => _fetch(_next!)),
                          child: const Text('Продолжить поиск'),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
