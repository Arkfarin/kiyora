import 'package:material_ui/material_ui.dart';

import '../../core/state/backend_controller.dart';
import '../../core/theme/kiyora_theme.dart';
import 'audio_controls_settings.dart';

/// Full-height controls keep all ten bands accessible on narrow phones, while
/// desktop users get a restrained readable width around the main audio panel.
class AudioControlsPage extends StatelessWidget {
  const AudioControlsPage({super.key, required this.backend});

  final BackendController backend;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Звук и таймер сна')),
    body: LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: EdgeInsets.all(
          constraints.maxWidth < KiyoraMetrics.mobileBreakpoint
              ? KiyoraMetrics.space16
              : KiyoraMetrics.space24,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 980),
            child: AudioControlsSettings(backend: backend),
          ),
        ),
      ),
    ),
  );
}
