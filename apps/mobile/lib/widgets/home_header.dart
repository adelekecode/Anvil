import 'package:flutter/material.dart';

import '../models/anvil_event.dart';

/// "You" — the top of the home screen.
///
/// Your name is the title, because it is how everyone else sees this device.
/// Under it: whether you can be found, and the fingerprint. The fingerprint is
/// here rather than buried in settings because it is what someone reads aloud
/// when a friend wants to check they are connecting to the right device, and a
/// fingerprint two taps deep is a fingerprint nobody uses.
class HomeHeader extends StatelessWidget implements PreferredSizeWidget {
  const HomeHeader({
    super.key,
    required this.profile,
    required this.state,
    required this.onRename,
    required this.onDiagnostics,
  });

  final Profile? profile;
  final AnvilState state;
  final VoidCallback onRename;
  final VoidCallback onDiagnostics;

  static const _height = 88.0;

  @override
  Size get preferredSize => const Size.fromHeight(_height);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colours = theme.colorScheme;
    final quiet = theme.textTheme.bodySmall?.copyWith(
      color: colours.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final findable = state == AnvilState.discovering || state.inRoom;

    return AppBar(
      toolbarHeight: _height,
      centerTitle: false,
      titleSpacing: 16,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: 'Change your name',
            child: InkWell(
              onTap: onRename,
              borderRadius: BorderRadius.circular(8),
              child: Text(
                profile?.displayName ?? 'Anvil',
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: findable ? Colors.green : colours.outline,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  [
                    switch (state) {
                      AnvilState.discovering => 'Discoverable',
                      _ when state.inRoom => 'In a room',
                      _ => 'Not discoverable',
                    },
                    if (profile != null) profile!.fingerprint,
                  ].join('  ·  '),
                  overflow: TextOverflow.ellipsis,
                  style: quiet,
                ),
              ),
            ],
          ),
        ],
      ),
      actions: [
        IconButton(
          icon: const Icon(Icons.insights_outlined),
          tooltip: 'Diagnostics',
          onPressed: onDiagnostics,
        ),
        const SizedBox(width: 8),
      ],
    );
  }
}
