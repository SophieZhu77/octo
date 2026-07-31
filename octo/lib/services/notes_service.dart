import 'package:googleapis/tasks/v1.dart' as tasks;
import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'google_auth.dart';

/// AI-assigned urgency for a checkable item, set by GeminiService when the
/// item is created (either via voice/chat through CommandProcessor's
/// note-related functions, or via classifyPriority for items typed
/// directly in the Notes tab). [none]
/// exists only for items created before this feature existed, so old data
/// doesn't crash on a missing value - nothing sets it going forward.
enum NotePriority { high, medium, low, none }

extension NotePriorityTag on NotePriority {
  /// The literal string stashed in a Task's `notes` field. Empty for
  /// [none] since there's nothing worth writing for "no priority set".
  String get tag {
    switch (this) {
      case NotePriority.high:
        return 'high';
      case NotePriority.medium:
        return 'medium';
      case NotePriority.low:
        return 'low';
      case NotePriority.none:
        return '';
    }
  }

  static NotePriority fromTag(String? tag) {
    switch (tag) {
      case 'high':
        return NotePriority.high;
      case 'medium':
        return NotePriority.medium;
      case 'low':
        return NotePriority.low;
      default:
        return NotePriority.none;
    }
  }

  static NotePriority fromString(String? value) => fromTag(value);
}

/// One checkable line inside a note (e.g. "milk" inside "Grocery List").
/// Backed by a real Google Tasks subtask (a Task whose `parent` is the
/// note's own Task id), so `completed` is a real, individually-checkable
/// status rather than a line of text - Google Tasks / Calendar's side panel
/// will show the exact same checkboxes.
class NoteItem {
  final String id;
  final String title;
  final bool completed;
  final NotePriority priority;

  NoteItem({
    required this.id,
    required this.title,
    required this.completed,
    this.priority = NotePriority.none,
  });
}

/// One note/list (e.g. "Grocery List"), backed by a top-level Google Task,
/// with its checkable [items] as subtasks underneath it. [priority] covers
/// the note itself - separate from any individual item's priority, and
/// especially useful for bare reminder-style notes ("bill due", "call mom")
/// that get created with a title but no items at all, where there'd
/// otherwise be nowhere for an AI-judged urgency to attach to.
class NoteList {
  final String id;
  final String title;
  final List<NoteItem> items;
  final NotePriority priority;

  NoteList({
    required this.id,
    required this.title,
    required this.items,
    this.priority = NotePriority.none,
  });
}

/// Wraps the Google Tasks API so voice/text notes are saved to the user's
/// Google account (default task list) instead of only living on-device.
///
/// Each note is a top-level Task (its `title` is the note's name, e.g.
/// "Grocery List"). Each item inside it is its own child Task (a subtask,
/// linked via `parent`), which is what makes individual items checkable -
/// earlier this stored every item as one line of text in the parent's
/// `notes` field, which couldn't be checked off individually.
class NotesService {
  Future<tasks.TasksApi?> _getTasksApi() async {
    final googleUser = await googleSignIn.signIn();
    if (googleUser == null) return null;

    final authClient = await googleSignIn.authenticatedClient();
    if (authClient == null) return null;

    return tasks.TasksApi(authClient);
  }

  /// Google Tasks has no native priority field, so it's stashed as a small
  /// tag in the item's own `notes` field (e.g. "priority:high") - invisible
  /// anywhere else, since nothing in this app surfaces an item's raw notes
  /// text. Returns null (leave `notes` unset) for [NotePriority.none].
  String? _encodePriority(NotePriority priority) {
    if (priority == NotePriority.none) return null;
    return 'priority:${priority.tag}';
  }

  NotePriority _decodePriority(String? notes) {
    final trimmed = notes?.trim() ?? '';
    if (!trimmed.startsWith('priority:')) return NotePriority.none;
    return NotePriorityTag.fromTag(trimmed.substring('priority:'.length).trim());
  }

  /// Creates a brand new note/list, AI-tagged with [priority] on the note
  /// itself. [firstItem], if given, becomes its first checkable item,
  /// separately AI-tagged with [firstItemPriority] (usually the same
  /// value - a create action only carries one Gemini-judged priority, but
  /// the two are independent fields since renaming/re-prioritizing one
  /// shouldn't silently change the other).
  Future<void> createNote(
    String title, {
    String firstItem = '',
    NotePriority priority = NotePriority.none,
    NotePriority firstItemPriority = NotePriority.none,
  }) async {
    final api = await _getTasksApi();
    if (api == null) return;

    final parent = await api.tasks.insert(
      tasks.Task(title: title, notes: _encodePriority(priority)),
      '@default',
    );

    final trimmed = firstItem.trim();
    if (trimmed.isNotEmpty && parent.id != null) {
      await api.tasks.insert(
        tasks.Task(title: trimmed, notes: _encodePriority(firstItemPriority)),
        '@default',
        parent: parent.id,
      );
    }
  }

  /// Adds [itemTitle] as a new checkable item under an existing note,
  /// tagged with its AI-determined [priority].
  Future<void> addItem({
    required String noteId,
    required String itemTitle,
    NotePriority priority = NotePriority.none,
  }) async {
    final api = await _getTasksApi();
    if (api == null) return;

    await api.tasks.insert(
      tasks.Task(title: itemTitle, notes: _encodePriority(priority)),
      '@default',
      parent: noteId,
    );
  }

  /// Marks a single item checked/unchecked - a real Tasks status change,
  /// not a text edit.
  Future<void> setItemChecked({
    required String itemId,
    required bool checked,
  }) async {
    final api = await _getTasksApi();
    if (api == null) return;

    final patch = tasks.Task(status: checked ? 'completed' : 'needsAction');
    await api.tasks.patch(patch, '@default', itemId);
  }

  Future<void> deleteItem(String itemId) async {
    final api = await _getTasksApi();
    if (api == null) return;

    await api.tasks.delete('@default', itemId);
  }

  /// Renames a note/list itself (not one of its items).
  Future<void> renameNote({required String noteId, required String title}) async {
    final api = await _getTasksApi();
    if (api == null) return;

    await api.tasks.patch(tasks.Task(title: title), '@default', noteId);
  }

  /// Deletes an entire note/list. Google Tasks automatically deletes its
  /// subtasks (items) along with it.
  Future<void> deleteNote(String noteId) async {
    final api = await _getTasksApi();
    if (api == null) return;

    await api.tasks.delete('@default', noteId);
  }

  /// Fetches every note/list and groups their checkable items underneath
  /// them, newest-list-first. A single Tasks API call returns everything
  /// (top-level notes and their item subtasks are both just Tasks,
  /// distinguished by whether `parent` is set), so this groups them
  /// client-side rather than making one request per note.
  ///
  /// Also handles one-time migration: notes created before this feature
  /// existed stored their items as lines of text in the parent's `notes`
  /// field instead of as real subtasks. If such a note is found (has body
  /// text but no subtasks yet), its lines are split out into real checkable
  /// items and the old text field is cleared, so old notes don't just look
  /// empty after this update.
  Future<List<NoteList>> fetchNotes() async {
    final api = await _getTasksApi();
    if (api == null) return [];

    final result = await api.tasks.list(
      '@default',
      showCompleted: true,
      showHidden: true,
    );
    final all = result.items ?? [];

    // High-priority notes float to the top of the whole screen, same as
    // high-priority items float to the top within a list. Equal priority
    // falls back to most-recently-touched first, which is what this sorted
    // on exclusively before priority existed.
    const listRank = {
      NotePriority.high: 0,
      NotePriority.medium: 1,
      NotePriority.low: 2,
      NotePriority.none: 1,
    };
    final parents = all.where((t) => t.parent == null && t.title != null).toList();
    parents.sort((a, b) {
      final priorityCompare =
          listRank[_decodePriority(a.notes)]!.compareTo(listRank[_decodePriority(b.notes)]!);
      if (priorityCompare != 0) return priorityCompare;
      return (b.updated ?? '').compareTo(a.updated ?? '');
    });

    final lists = <NoteList>[];
    for (final parent in parents) {
      final parentId = parent.id;
      if (parentId == null) continue;

      var children = all.where((t) => t.parent == parentId).toList();

      // Legacy migration: an old-style note with body text but no real
      // subtasks yet - split its lines into actual checkable items once.
      // Guarded against a note's `notes` field actually holding a
      // "priority:xxx" tag rather than old bullet content - without this
      // check, a freshly-created empty note with a priority tag would get
      // "migrated" into a single fake item literally titled "priority:high".
      final legacyBody = parent.notes?.trim() ?? '';
      if (children.isEmpty && legacyBody.isNotEmpty && !legacyBody.startsWith('priority:')) {
        final lines = legacyBody
            .split('\n')
            .map((l) => l.replaceFirst(RegExp(r'^-\s*'), '').trim())
            .where((l) => l.isNotEmpty)
            .toList();

        for (final line in lines) {
          await api.tasks.insert(tasks.Task(title: line), '@default', parent: parentId);
        }
        await api.tasks.patch(tasks.Task(notes: null), '@default', parentId);

        // Re-fetch just this note's new children rather than the whole list.
        final refreshed = await api.tasks.list('@default', showCompleted: true, showHidden: true);
        children = (refreshed.items ?? []).where((t) => t.parent == parentId).toList();
      }

      // High-priority items float to the top within each list; items of
      // equal priority keep their original Tasks `position` order rather
      // than however Dart's (unstable) sort happens to leave them.
      // Completed items always sink to the bottom regardless of priority -
      // once something's done, its urgency is moot.
      const rank = {
        NotePriority.high: 0,
        NotePriority.medium: 1,
        NotePriority.low: 2,
        NotePriority.none: 1,
      };
      children.sort((a, b) {
        final aCompleted = a.status == 'completed';
        final bCompleted = b.status == 'completed';
        if (aCompleted != bCompleted) return aCompleted ? 1 : -1;

        final priorityCompare = rank[_decodePriority(a.notes)]!.compareTo(rank[_decodePriority(b.notes)]!);
        if (priorityCompare != 0) return priorityCompare;

        return (a.position ?? '').compareTo(b.position ?? '');
      });

      lists.add(NoteList(
        id: parentId,
        title: parent.title ?? 'Untitled Note',
        priority: _decodePriority(parent.notes),
        items: children
            .where((t) => t.id != null && t.title != null)
            .map((t) => NoteItem(
                  id: t.id!,
                  title: t.title!,
                  completed: t.status == 'completed',
                  priority: _decodePriority(t.notes),
                ))
            .toList(),
      ));
    }

    return lists;
  }
}