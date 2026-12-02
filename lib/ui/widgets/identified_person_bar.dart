import 'package:flutter/material.dart';

import '../../data/models/punch_not_allowed.dart';
import '../kiosk_theme.dart';

/// Step-1 header that keeps the collaborator identified by the last rejection
/// on screen: name, employee number and a button to drop the punch entirely.
///
/// "Elegir otro registro" returns to step 1 with the daily sequence dimmed, and
/// by then the rejection dialog is gone. Without this bar the collaborator
/// would no longer see who the kiosk is registering for, and a second person
/// could finish the punch by mistake. The button restores the pristine waiting
/// view, exactly like "Volver al inicio" in the rejection dialog (§6.3).
class IdentifiedPersonBar extends StatelessWidget {
  const IdentifiedPersonBar({
    super.key,
    required this.person,
    required this.onCancel,
  });

  /// The collaborator the kiosk identified, as reported by the server.
  final PunchNotAllowed person;

  /// "No registrar nada": drops the identified collaborator. `null` disables
  /// the button while a request is in flight.
  final VoidCallback? onCancel;

  static const String caption = 'Persona detectada';
  static const String cancelLabel = 'No registrar nada';

  @override
  Widget build(BuildContext context) {
    final employeeNumber = person.employeeNumber;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: KioskSpacing.sm,
        vertical: KioskSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: KioskColors.brandSoft,
        borderRadius: KioskRadius.bannerRadius,
        border: Border.all(color: KioskColors.border),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // On a narrow screen the button would squeeze the name, so it drops
          // to its own line, aligned right.
          final narrow = constraints.maxWidth < 520;

          final details = Row(
            children: [
              const Icon(
                Icons.person_rounded,
                size: 22,
                color: KioskColors.brand,
              ),
              const SizedBox(width: KioskSpacing.xs),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(caption, style: KioskText.caption),
                    const SizedBox(height: 2),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: KioskSpacing.xs,
                      runSpacing: 2,
                      children: [
                        if (person.userName.isNotEmpty)
                          Text(
                            person.userName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: KioskText.optionTitle,
                          ),
                        if (employeeNumber != null && employeeNumber.isNotEmpty)
                          Text(
                            'N.º $employeeNumber',
                            style: KioskText.secondary,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );

          final action = TextButton.icon(
            onPressed: onCancel,
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 44),
              padding: const EdgeInsets.symmetric(horizontal: KioskSpacing.sm),
              textStyle: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
            icon: const Icon(Icons.close_rounded, size: 18),
            label: const Text(cancelLabel),
          );

          if (narrow) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                details,
                Align(alignment: Alignment.centerRight, child: action),
              ],
            );
          }

          return Row(
            children: [
              Expanded(child: details),
              const SizedBox(width: KioskSpacing.sm),
              action,
            ],
          );
        },
      ),
    );
  }
}
