import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'care_settings.dart';

class PinInput extends StatelessWidget {
  const PinInput({
    super.key,
    required this.controller,
    required this.label,
    required this.onComplete,
    this.focusNode,
    this.autofocus = false,
    this.readOnly = false,
    this.legacy = false,
    this.onChanged,
  });

  final TextEditingController controller;
  final String label;
  final ValueChanged<String> onComplete;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool readOnly;
  final bool legacy;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final field = TextField(
      controller: controller,
      focusNode: focusNode,
      autofocus: autofocus,
      obscureText: true,
      obscuringCharacter: '●',
      autocorrect: false,
      enableSuggestions: false,
      enableInteractiveSelection: false,
      readOnly: readOnly,
      keyboardType: legacy ? TextInputType.visiblePassword : TextInputType.number,
      textInputAction: TextInputAction.done,
      inputFormatters: legacy
          ? [LengthLimitingTextInputFormatter(SettingsPassword.maxLength)]
          : [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(SettingsPassword.pinLength)],
      style: legacy ? null : const TextStyle(color: Colors.transparent),
      cursorColor: legacy ? null : Colors.transparent,
      decoration: InputDecoration(
        labelText: legacy ? label : null,
        border: legacy ? null : InputBorder.none,
      ),
      onChanged: (value) {
        onChanged?.call(value);
        if (!legacy && SettingsPassword.validForCreation(value)) onComplete(value);
      },
      onSubmitted: legacy ? onComplete : null,
    );
    if (legacy) return field;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        SizedBox(
          height: 52,
          child: Stack(
            fit: StackFit.expand,
            children: [
              field,
              IgnorePointer(
                child: ExcludeSemantics(
                  child: ListenableBuilder(
                    listenable: controller,
                    builder: (context, _) => Row(
                      children: [
                        for (var i = 0; i < SettingsPassword.pinLength; i++)
                          Expanded(
                            child: Container(
                              margin: const EdgeInsets.symmetric(horizontal: 2),
                              decoration: BoxDecoration(
                                border: Border.all(color: i == controller.text.length ? colors.primary : colors.outline),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              alignment: Alignment.center,
                              child: Text(i < controller.text.length ? '●' : ''),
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
      ],
    );
  }
}
