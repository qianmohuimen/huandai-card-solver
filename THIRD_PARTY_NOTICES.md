# Third-Party Notices

This project bundles pre-trained ONNX model weights (`models/landlord.onnx`, `models/landlord_up.onnx`, `models/landlord_down.onnx`) derived from the open-source DouZero project:

## DouZero (ICML 2021)
- **Upstream Repository**: https://github.com/kwai/DouZero
- **Paper**: *DouZero: Mastering DouDizhu with Self-Play Deep Reinforcement Learning* (Daochen Zha et al., ICML 2021)
- **License**: Apache License 2.0 (https://www.apache.org/licenses/LICENSE-2.0)
- **Usage**: The three WP (Win-Probability) neural network weights are executed locally offline via the pure C# ONNX parser/inference engine in `DouZeroPure.cs` with zero external runtime dependencies.

All original source code in this repository (`HuandaiVision.cs`, `DouDizhuAI.cs`, `DouZeroPure.cs`, `huandai-helper.ps1`, launcher scripts, and documentation) is licensed under the MIT License (see `LICENSE`).
