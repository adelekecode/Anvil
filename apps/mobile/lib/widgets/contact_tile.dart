import 'package:flutter/material.dart';

import '../models/anvil_event.dart';
import '../util/ago.dart';
import '../util/initials.dart';

/// Someone this device has talked to before, nearby or not.
class ContactTile extends StatelessWidget {
  const ContactTile({
    super.key,
    required this.contact,
    required this.nearby,
    this.onTap,
    this.onCall,
  });

  final Contact contact;
  final bool nearby;
  final VoidCallback? onTap;
  final VoidCallback? onCall;

  @override
  Widget build(BuildContext context) {
    final colours = Theme.of(context).colorScheme;
    final warn = contact.trust.needsWarning;

    return ListTile(
      onTap: onTap,
      leading: Stack(
        clipBehavior: Clip.none,
        children: [
          CircleAvatar(
            backgroundColor: warn ? colours.errorContainer : colours.secondaryContainer,
            child: warn
                ? Icon(Icons.priority_high, color: colours.onErrorContainer)
                : Text(initialOf(contact.displayName)),
          ),
          if (nearby)
            Positioned(
              right: -1,
              bottom: -1,
              child: Container(
                width: 13,
                height: 13,
                decoration: BoxDecoration(
                  color: Colors.green,
                  shape: BoxShape.circle,
                  border: Border.all(color: colours.surface, width: 2),
                ),
              ),
            ),
        ],
      ),
      title: Row(
        children: [
          Flexible(child: Text(contact.displayName, overflow: TextOverflow.ellipsis)),
          if (contact.trust == PeerTrust.verified) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: 'Checked in person',
              child: Icon(Icons.verified, size: 16, color: colours.primary),
            ),
          ],
        ],
      ),
      subtitle: warn
          ? Text('Identity changed', style: TextStyle(color: colours.error))
          : Text(nearby ? 'Nearby now' : 'Last talked ${daysAgo(contact.lastContact)}'),
      trailing: onCall == null
          ? null
          : IconButton(
              icon: const Icon(Icons.call),
              tooltip: 'Call ${contact.displayName}',
              onPressed: onCall,
            ),
    );
  }
}
