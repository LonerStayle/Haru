import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/date_format.dart';
import '../../domain/category.dart';
import '../category/categories_controller.dart';
import 'calendar_event.dart';
import 'calendar_providers.dart';
import 'calendar_settings.dart';
import 'google_inbox.dart';

String _inboxTitle(CalendarSettings settings) => settings.googleTasks.connected
    ? (settings.connected ? 'Google 일정·할 일 대기함' : 'Google 할 일 대기함')
    : 'Google 일정 대기함';

String _emptyText(CalendarSettings settings) =>
    settings.googleTasks.connected ? '분류할 항목이 없어요' : '분류할 일정이 없어요';

class GoogleInboxLink extends ConsumerWidget {
  const GoogleInboxLink({super.key, this.onlyPending = false});
  final bool onlyPending;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(calendarSettingsProvider);
    if (!settings.connected && !settings.googleTasks.connected) {
      return const SizedBox.shrink();
    }
    final items = ref.watch(googleInboxItemsProvider);
    final count = items.asData?.value.length ?? 0;
    if (onlyPending && count == 0) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: onlyPending
          ? const EdgeInsets.fromLTRB(20, 0, 20, 12)
          : const EdgeInsets.only(top: 12),
      child: Material(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          leading: const Icon(Icons.inbox_outlined),
          textColor: scheme.onSecondaryContainer,
          iconColor: scheme.onSecondaryContainer,
          title: Text(_inboxTitle(settings)),
          subtitle: Text(
            items.hasError
                ? '목록을 다시 불러와 주세요'
                : count > 0
                ? '$count건의 카테고리를 골라 주세요'
                : _emptyText(settings),
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const GoogleInboxScreen()),
          ),
        ),
      ),
    );
  }
}

class GoogleInboxScreen extends ConsumerStatefulWidget {
  const GoogleInboxScreen({super.key});
  @override
  ConsumerState<GoogleInboxScreen> createState() => _InboxState();
}

class _InboxState extends ConsumerState<GoogleInboxScreen> {
  (CalendarProvider, String, String?)? _busy;
  String? _error;

  Future<void> _resolve(InboxItem item, Category? category) async {
    if (_busy != null) return;
    setState(() {
      _busy = (item.provider, item.calendarId, item.event.id);
      _error = null;
    });
    try {
      if (category == null) {
        await ref
            .read(googleInboxProvider)
            .remove(
              item.calendarId,
              item.event.id!,
              skip: true,
              provider: item.provider,
            );
      } else {
        final sync = ref.read(calendarSyncServiceFor(item.provider));
        if (sync == null ||
            !ref
                .read(calendarSettingsProvider)
                .viewFor(item.provider)
                .connected) {
          throw StateError('Google 연결이 필요해요');
        }
        await sync.acceptGoogleEvent(item, category);
      }
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            category == null
                ? '건너뛰었어요. Google 원본은 그대로예요.'
                : '${category.label}에 추가했어요.',
          ),
        ),
      );
    } catch (_) {
      if (mounted) {
        setState(() => _error = '처리하지 못했어요. 연결 상태를 확인하고 다시 시도해 주세요.');
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = ref.watch(googleInboxItemsProvider);
    return Scaffold(
      appBar: AppBar(
        title: Text(_inboxTitle(ref.watch(calendarSettingsProvider))),
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: items.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (_, _) => Center(
                child: TextButton(
                  onPressed: () => ref.invalidate(googleInboxItemsProvider),
                  child: const Text('대기함 다시 불러오기'),
                ),
              ),
              data: _list,
            ),
          ),
        ),
      ),
    );
  }

  Widget _list(List<InboxItem> rows) {
    if (rows.isEmpty) {
      return Center(
        child: Text(_emptyText(ref.watch(calendarSettingsProvider))),
      );
    }
    final categories = ref.watch(activeCategoriesProvider);
    final theme = Theme.of(context);
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
      itemCount: rows.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '분류 대기 ${rows.length}건',
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                const Text('카테고리를 고르면 하루에 추가돼요. 건너뛰어도 Google 원본은 유지돼요.'),
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                if (categories.hasError)
                  TextButton(
                    onPressed: () => ref.invalidate(activeCategoriesProvider),
                    child: const Text('카테고리 다시 불러오기'),
                  )
                else if (categories.isLoading)
                  const LinearProgressIndicator()
                else if (categories.asData?.value.isEmpty ?? true)
                  const Text('사용할 카테고리를 먼저 만들어 주세요.'),
              ],
            ),
          );
        }
        return _card(rows[i - 1], categories.asData?.value ?? const []);
      },
    );
  }

  Widget _card(InboxItem item, List<Category> choices) {
    final theme = Theme.of(context);
    final event = item.event;
    final task = item.provider == CalendarProvider.googleTasks;
    final day = event.start?.value?.toLocal();
    final label = event.title?.trim();
    final repeat = event.recurrence;
    return Card(
      key: ValueKey((item.provider, item.calendarId, event.id)),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              label == null || label.isEmpty ? '(제목 없음)' : label,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            if (task) ...[
              Text(
                day == null
                    ? 'Google 할 일 · 날짜 없음'
                    : 'Google 할 일 · ${day.year}년 ${KoDate.pretty(day)}',
              ),
              if (event.description?.isNotEmpty == true)
                Text(
                  event.description!,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
            ] else
              Text(
                '${day!.year}년 ${KoDate.pretty(day)} · ${event.start!.isAllDay ? "종일" : KoDate.time(day)}',
              ),
            if (repeat != null)
              Text(
                repeat.rule?.describe(until: repeat.until) ??
                    'Google에서 관리하는 반복 일정',
              ),
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: [
                TextButton(
                  onPressed: _busy == null ? () => _resolve(item, null) : null,
                  style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
                  child: const Text('건너뛰기'),
                ),
                if (choices.isNotEmpty)
                  PopupMenuButton<Category>(
                    enabled: _busy == null,
                    tooltip: '카테고리를 골라 추가',
                    onSelected: (category) => _resolve(item, category),
                    itemBuilder: (_) => [
                      for (final c in choices)
                        PopupMenuItem(
                          value: c,
                          child: Row(
                            children: [
                              Icon(c.icon, color: c.color),
                              const SizedBox(width: 12),
                              Flexible(child: Text(c.label)),
                            ],
                          ),
                        ),
                    ],
                    child: Ink(
                      decoration: BoxDecoration(
                        color: theme.colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                        child: Text(
                          _busy == (item.provider, item.calendarId, event.id)
                              ? '처리 중…'
                              : '카테고리 선택',
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: theme.colorScheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
