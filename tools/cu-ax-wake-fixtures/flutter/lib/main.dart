// WAI Wake Fixture (Flutter):与 shared/fixture.html 同一份内容,用 Semantics 标签对齐。
// 所有控件一次性建出(不用 ListView.builder),保证语义树里一个不缺。
import 'package:flutter/material.dart';

void main() => runApp(const WakeFixtureApp());

class WakeFixtureApp extends StatelessWidget {
  const WakeFixtureApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      title: 'WAI Wake Fixture',
      debugShowCheckedModeBanner: false,
      home: FixturePage(),
    );
  }
}

class FixturePage extends StatefulWidget {
  const FixturePage({super.key});

  @override
  State<FixturePage> createState() => _FixturePageState();
}

class _FixturePageState extends State<FixturePage> {
  final List<bool> _checks = List<bool>.filled(5, false);

  @override
  Widget build(BuildContext context) {
    String two(int i) => i.toString().padLeft(2, '0');
    return Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('WAI Wake Fixture', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var i = 1; i <= 30; i++)
                  OutlinedButton(onPressed: () {}, child: Text('wake-btn-${two(i)}')),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              children: [
                for (var i = 1; i <= 5; i++)
                  Semantics(
                    label: 'wake-link-$i',
                    link: true,
                    excludeSemantics: true,
                    onTap: () {},
                    child: InkWell(
                      onTap: () {},
                      child: Text('wake-link-$i',
                          style: const TextStyle(color: Colors.blue, decoration: TextDecoration.underline)),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: 300,
              child: Semantics(
                label: 'wake-input',
                textField: true,
                child: const TextField(
                  decoration: InputDecoration(labelText: 'wake-input', hintText: 'wake-input'),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              children: [
                for (var i = 0; i < 5; i++)
                  Semantics(
                    label: 'wake-check-${i + 1}',
                    excludeSemantics: true,
                    checked: _checks[i],
                    onTap: () => setState(() => _checks[i] = !_checks[i]),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Checkbox(value: _checks[i], onChanged: (v) => setState(() => _checks[i] = v ?? false)),
                        Text('wake-check-${i + 1}'),
                      ],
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
