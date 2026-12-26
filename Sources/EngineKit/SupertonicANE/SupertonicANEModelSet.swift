import Foundation

/// Where SuperTonic 3's Neural Engine model set lives: `supertonic-3-ane`.
///
/// The set is the four SuperTonic 3 networks converted to Core ML at fixed sizes 64, 128 and 256 (one
/// multi-function `.mlmodelc` per network, functions `b64`/`b128`/`b256`), plus the text indexer and the ten
/// preset voice styles. `scripts/supertonic-ane/` rebuilds it from the upstream ONNX release. It is resolved
/// like the Qwen sets (`QwenANEModelSet`): `GLOAM_SUPERTONIC_ANE_MODELS`, the `supertonicANEModelsPath`
/// default, the App Group's shared `Models/supertonic-3-ane/`, then the per-app Application Support folder.
extension QwenANEModelSet {
    public static let supertonic3 = QwenANEModelSet(
        backend: .supertonicANE, folderName: "supertonic-3-ane",
        environmentKey: "GLOAM_SUPERTONIC_ANE_MODELS", defaultsKey: "supertonicANEModelsPath",
        requiredFiles: [
            "coreml/duration_predictor.mlmodelc", "coreml/text_encoder.mlmodelc",
            "coreml/vector_estimator.mlmodelc", "coreml/vocoder.mlmodelc",
            "unicode_indexer.json", "voice_styles/F1.json",
        ])
}
