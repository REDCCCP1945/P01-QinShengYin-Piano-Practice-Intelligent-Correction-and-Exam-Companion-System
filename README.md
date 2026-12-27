# 琴声引 V1.0

**软件全称：** “琴声引”——基于手机APP端声音采集与自适应分析的钢琴弹奏智能纠错与考级升学陪练系统

**著作权人：** 陕西理工大学

## 简介

面向家庭练琴与考级备考场景的 Flutter 移动端应用。应用在手机本地完成环境自适应采集、音高与节奏分析、力度分析、五维评分与成长档案，解决嘈杂家庭环境中收音不稳、练习缺少即时纠错与长期记录的问题。

## 运行环境

- Flutter 3.x（Dart SDK `^3.14.4`）
- Android 构建需 Android SDK；iOS 构建需 Xcode

## 启动与测试

```bash
flutter pub get
flutter run
flutter test
```

自动化测试共 63 项（`test/assessment_test.dart`、`test/main_test.dart`）。

## 目录结构

| 路径 | 说明 |
|---|---|
| `lib/main.dart` | 应用主界面、练习流程与状态管理 |
| `lib/assessment.dart` | 环境指纹、谱减、评分与强化清单规则 |
| `lib/musicxml.dart` | MusicXML 曲谱解析 |
| `android/` | Android 构建配置与原生通道（`MainActivity.kt`） |
| `ios/` | iOS 工程配置 |
| `test/` | 规则与 Widget 测试 |

## 边界说明

- 本版本不接入云端服务与账号体系，不主动上传音频或个人信息。
- 曲谱导入由使用单位确认版权或授权；仓库不含第三方曲库。
- 本仓库为软件著作权登记对应的源代码公开工程，仅包含自编源码、合成样本与说明文档，不包含申报材料与真实用户数据。
