import 'package:flutter/material.dart';
import '../services/notes_service.dart';
import '../services/gemini_service.dart';
import '../theme/app_colors.dart';

/// Note: the state class is public (not `_NotesTabState`) so
/// MainTabNavigator can hold a GlobalKey to it and call [refresh] after the
/// app-wide "Ask Octo" bar creates/changes a note from any tab.
class NotesTab extends StatefulWidget {
  final GeminiService geminiService;
  const NotesTab({super.key, required this.geminiService});

  @override
  State<NotesTab> createState() => NotesTabState();
}

class NotesTabState extends State<NotesTab> {
  final NotesService _notesService = NotesService();

  List<NoteList> _notes = [];
  bool _isLoading = false;

  // One "add item" text field per note/list, keyed by list id so typed-but-
  // not-yet-submitted text survives a refresh triggered by some other list.
  final Map<String, TextEditingController> _addItemControllers = {};

  @override
  void initState() {
    super.initState();
    _fetchNotes();
  }

  @override
  void dispose() {
    for (final c in _addItemControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  /// Called by MainTabNavigator after the global "Ask Octo" bar creates or
  /// changes a note, so this list reflects it without a manual sync tap.
  void refresh() => _fetchNotes();

  TextEditingController _controllerFor(String listId) {
    return _addItemControllers.putIfAbsent(listId, () => TextEditingController());
  }

  Future<void> _fetchNotes() async {
    setState(() => _isLoading = true);
    try {
      final notes = await _notesService.fetchNotes();
      setState(() => _notes = notes);
    } catch (e) {
      debugPrint("Note fetch failed: $e");
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _toggleItem(NoteItem item) async {
    try {
      await _notesService.setItemChecked(itemId: item.id, checked: !item.completed);
      _fetchNotes();
    } catch (e) {
      debugPrint("Item toggle failed: $e");
      _showError("Couldn't update that item: ${e.toString().replaceAll('Exception: ', '')}");
    }
  }

  Future<void> _addItem(NoteList list) async {
    final controller = _controllerFor(list.id);
    final text = controller.text.trim();
    if (text.isEmpty) return;
    controller.clear();

    try {
      // Items typed straight into this field don't go through
      // CommandProcessor at all, so this is the one place
      // that needs its own AI classification call to give manually-added
      // items the same priority tagging as voice/chat-added ones.
      final priorityTag = await widget.geminiService.classifyPriority(text);
      await _notesService.addItem(
        noteId: list.id,
        itemTitle: text,
        priority: NotePriorityTag.fromString(priorityTag),
      );
      _fetchNotes();
    } catch (e) {
      debugPrint("Item add failed: $e");
      _showError("Couldn't add that item: ${e.toString().replaceAll('Exception: ', '')}");
    }
  }

  Future<void> _deleteItem(NoteItem item) async {
    try {
      await _notesService.deleteItem(item.id);
      _fetchNotes();
    } catch (e) {
      debugPrint("Item delete failed: $e");
      _showError("Couldn't delete that item: ${e.toString().replaceAll('Exception: ', '')}");
    }
  }

  Future<void> _showCreateListDialog() async {
    final controller = TextEditingController();
    final title = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text("New note", style: TextStyle(color: AppColors.labelPrimary)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(color: AppColors.labelPrimary),
          decoration: const InputDecoration(
            hintText: "e.g. Grocery List",
            hintStyle: TextStyle(color: AppColors.labelTertiary),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(null),
            child: const Text("Cancel", style: TextStyle(color: AppColors.labelTertiary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text("Create", style: TextStyle(color: AppColors.accent)),
          ),
        ],
      ),
    );

    if (title == null || title.trim().isEmpty) return;
    try {
      final trimmedTitle = title.trim();
      // A bare note title (no items yet) is often functionally a single
      // reminder-style entry - e.g. "Bill due" - so it gets the same AI
      // priority classification items do, rather than only classifying
      // once actual items exist underneath it.
      final priorityTag = await widget.geminiService.classifyPriority(trimmedTitle);
      await _notesService.createNote(
        trimmedTitle,
        priority: NotePriorityTag.fromString(priorityTag),
      );
      _fetchNotes();
    } catch (e) {
      debugPrint("Note create failed: $e");
      _showError("Couldn't create note: ${e.toString().replaceAll('Exception: ', '')}");
    }
  }

  Future<void> _showRenameDialog(NoteList list) async {
    final controller = TextEditingController(text: list.title);
    final title = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text("Rename note", style: TextStyle(color: AppColors.labelPrimary)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(color: AppColors.labelPrimary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(null),
            child: const Text("Cancel", style: TextStyle(color: AppColors.labelTertiary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text("Save", style: TextStyle(color: AppColors.accent)),
          ),
        ],
      ),
    );

    if (title == null || title.trim().isEmpty || title.trim() == list.title) return;
    try {
      await _notesService.renameNote(noteId: list.id, title: title.trim());
      _fetchNotes();
    } catch (e) {
      debugPrint("Note rename failed: $e");
      _showError("Couldn't rename note: ${e.toString().replaceAll('Exception: ', '')}");
    }
  }

  Future<void> _confirmDeleteList(NoteList list) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text("Delete note?", style: TextStyle(color: AppColors.labelPrimary)),
        content: Text(
          'Remove "${list.title}" and all its items?',
          style: const TextStyle(color: AppColors.labelSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text("Cancel", style: TextStyle(color: AppColors.labelTertiary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text("Delete", style: TextStyle(color: AppColors.danger)),
          ),
        ],
      ),
    );

    if (confirmed != true) return;
    try {
      await _notesService.deleteNote(list.id);
      _addItemControllers.remove(list.id)?.dispose();
      _fetchNotes();
    } catch (e) {
      debugPrint("Note delete failed: $e");
      _showError("Couldn't delete note: ${e.toString().replaceAll('Exception: ', '')}");
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      color: AppColors.accent,
      backgroundColor: AppColors.surface,
      onRefresh: _fetchNotes,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 100),
        children: [
          Row(
            children: [
              Expanded(child: Text("Notes", style: Theme.of(context).textTheme.headlineLarge)),
              IconButton(
                icon: const Icon(Icons.add_circle_rounded, color: AppColors.accent, size: 28),
                onPressed: _showCreateListDialog,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Icon(_isLoading ? Icons.sync : Icons.checklist_rtl_rounded, size: 14, color: AppColors.labelTertiary),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  "Tap a checkbox to check items off, or a title to rename a list.",
                  style: TextStyle(color: AppColors.labelTertiary, fontSize: 13),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          if (_notes.isEmpty)
            Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(20),
              ),
              child: const Center(
                child: Text(
                  "No notes yet.\nPull down to refresh, or ask Octo to make one.",
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppColors.labelTertiary),
                ),
              ),
            )
          else
            ..._notes.map(_buildListCard),
        ],
      ),
    );
  }

  /// Always-visible priority indicator (small colored dot + text), used on
  /// both list cards and item rows. Earlier this only showed a dot for
  /// high/low and stayed silent for medium, on the idea that most items
  /// wouldn't need to be badged - in practice that made priority invisible
  /// for the common case, since most AI-classified items land on medium,
  /// and there was no way to tell the feature was even doing anything.
  /// Now every real priority (not [NotePriority.none], which only occurs
  /// on pre-feature legacy data with nothing recorded at all) gets a
  /// distinct color: red/high, orange/medium, gray/low.
  Widget? _priorityChip(NotePriority priority) {
    late final Color color;
    late final Color bgColor;
    late final String label;
    switch (priority) {
      case NotePriority.high:
        color = AppColors.danger;
        bgColor = AppColors.dangerMuted;
        label = "High";
        break;
      case NotePriority.medium:
        color = AppColors.warning;
        bgColor = AppColors.warningMuted;
        label = "Med";
        break;
      case NotePriority.low:
        color = AppColors.labelQuaternary;
        bgColor = AppColors.labelQuaternaryMuted;
        label = "Low";
        break;
      case NotePriority.none:
        return null;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(color: color, fontSize: 10, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  Widget _buildListCard(NoteList list) {
    final controller = _controllerFor(list.id);
    final priorityChip = _priorityChip(list.priority);

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.checklist_rounded, color: AppColors.accent, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: GestureDetector(
                  onTap: () => _showRenameDialog(list),
                  child: Text(
                    list.title,
                    style: const TextStyle(
                      color: AppColors.labelPrimary,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              if (priorityChip != null) ...[
                priorityChip,
                const SizedBox(width: 4),
              ],
              IconButton(
                icon: const Icon(Icons.delete_outline_rounded, color: AppColors.labelQuaternary, size: 20),
                onPressed: () => _confirmDeleteList(list),
              ),
            ],
          ),
          if (list.items.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 8, left: 4, bottom: 4),
              child: Text("No items yet.", style: TextStyle(color: AppColors.labelTertiary, fontSize: 13)),
            )
          else
            ...list.items.map((item) => _buildItemRow(item)),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  style: const TextStyle(color: AppColors.labelPrimary, fontSize: 14),
                  onSubmitted: (_) => _addItem(list),
                  decoration: InputDecoration(
                    hintText: "Add item...",
                    hintStyle: const TextStyle(color: AppColors.labelTertiary, fontSize: 13),
                    isDense: true,
                    filled: true,
                    fillColor: AppColors.surfaceElevated,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.add_circle_rounded, color: AppColors.accent),
                onPressed: () => _addItem(list),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildItemRow(NoteItem item) {
    // Priority stops being worth showing once an item's checked off - its
    // urgency is moot at that point - so the chip is only built for
    // still-open items.
    final priorityChip = item.completed ? null : _priorityChip(item.priority);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Checkbox(
            value: item.completed,
            activeColor: AppColors.accent,
            onChanged: (_) => _toggleItem(item),
          ),
          Expanded(
            child: Text(
              item.title,
              style: TextStyle(
                color: item.completed ? AppColors.labelTertiary : AppColors.labelPrimary,
                decoration: item.completed ? TextDecoration.lineThrough : TextDecoration.none,
                fontSize: 14,
              ),
            ),
          ),
          if (priorityChip != null) ...[
            priorityChip,
            const SizedBox(width: 4),
          ],
          IconButton(
            icon: const Icon(Icons.close_rounded, color: AppColors.labelQuaternary, size: 16),
            onPressed: () => _deleteItem(item),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
          ),
        ],
      ),
    );
  }
}