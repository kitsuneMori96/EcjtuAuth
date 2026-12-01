import 'package:flutter/material.dart';

/// 运行日志视图。
class LogView extends StatelessWidget {
  const LogView({super.key, required this.lines});

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (lines.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          '暂无日志',
          style: TextStyle(color: scheme.outline, fontSize: 13),
        ),
      );
    }
    // 只渲染调用方已截断的少量行，Column 就够：
    // shrinkWrap + NeverScrollable 的嵌套 ListView 每次重建都要重算整个列表布局。
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < lines.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                lines[i],
                style: TextStyle(
                  fontSize: 12.5,
                  fontFamily: 'monospace',
                  color: i == 0 ? scheme.onSurface : scheme.outline,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
