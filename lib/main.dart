import 'package:flutter/material.dart';
import 'pairing_page.dart';

void main() => runApp(const YorisoiApp());

class YorisoiApp extends StatelessWidget {
  const YorisoiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: '歲月同安',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF496A5A)),
        useMaterial3: true,
      ),
      home: const RoleSelectionPage(),
    );
  }
}

class RoleSelectionPage extends StatelessWidget {
  const RoleSelectionPage({super.key});

  void _selected(BuildContext context, String role) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PairingPage(role: role),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Column(
                children: [
                  const Icon(Icons.favorite_rounded, size: 68, color: Color(0xFF496A5A)),
                  const SizedBox(height: 18),
                  Text('歲月同安', style: Theme.of(context).textTheme.displaySmall?.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  Text('Yorisoi', style: Theme.of(context).textTheme.titleLarge?.copyWith(color: Theme.of(context).colorScheme.primary, letterSpacing: 1.5)),
                  const SizedBox(height: 10),
                  const Text('相隔千里，願歲月同安'),
                  const SizedBox(height: 42),
                  RoleCard(
                    icon: Icons.people_alt_rounded,
                    title: '作為家人端使用',
                    description: '配對陪伴端並發起視訊通話',
                    onTap: () => _selected(context, 'family'),
                  ),
                  const SizedBox(height: 16),
                  RoleCard(
                    icon: Icons.home_rounded,
                    title: '作為陪伴端使用',
                    description: '確認家人端配對請求並接收來電',
                    onTap: () => _selected(context, 'companion'),
                  ),
                  const SizedBox(height: 28),
                  const Text('視訊通話測試版 0.4.0'),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class RoleCard extends StatelessWidget {
  const RoleCard({super.key, required this.icon, required this.title, required this.description, required this.onTap});

  final IconData icon;
  final String title;
  final String description;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Row(
            children: [
              Icon(icon, size: 42, color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 5),
                    Text(description),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      ),
    );
  }
}
