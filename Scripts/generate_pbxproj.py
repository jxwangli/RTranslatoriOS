#!/usr/bin/env python3
"""生成 RTranslatoriOS.xcodeproj/project.pbxproj。
在 Mac 上如需调整 Xcode 版本相关设置，可修改后重新运行本脚本，
或直接使用 project.yml + XcodeGen 生成工程。
"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "RTranslatoriOS.xcodeproj" / "project.pbxproj"

SOURCES = [
    "App/RTranslatoriOSApp.swift",
    "App/ContentView.swift",
    "Core/Language.swift",
    "Core/TranslationEngine.swift",
    "Core/MockTranslationEngine.swift",
    "Core/AppleTranslationEngine.swift",
    "Core/AppleTranslationBridge.swift",
    "Core/ONNXTranslationEngine.swift",
    "Core/MarianTranslationEngine.swift",
    "Core/EngineState.swift",
    "Core/SelfTest.swift",
    "Core/SpeechRecognitionService.swift",
    "Core/SpeechSynthesizer.swift",
    "Core/ModelManager.swift",
    "Core/ORT/ORTRuntime.swift",
    "Core/ORT/SentencePieceTokenizer.swift",
    "Core/ORT/NLLBTranslator.swift",
    "Core/ORT/MarianTranslator.swift",
    "Core/ORT/MarianVocabulary.swift",
    "Core/ORT/DebugTrace.swift",
    "Core/SystemAudio/SharedAudioRingBuffer.swift",
    "Core/SystemAudio/DarwinNotifications.swift",
    "Core/SystemAudio/AudioSocket.swift",
    "Core/SystemAudio/SystemAudioSource.swift",
    "Core/AudioSessionController.swift",
    "Core/MicSelfCheck.swift",
    "Core/CaptureAudioRecorder.swift",
    "Core/AudioRouteManager.swift",
    "Core/VideoSpeechService.swift",
    "Core/BluetoothConversationService.swift",
    "Features/TextTranslationView.swift",
    "Features/WalkieTalkieView.swift",
    "Features/ConversationView.swift",
    "Features/SettingsView.swift",
    "Features/BluetoothRoutePickerView.swift",
    "Features/VideoAudioTranslationView.swift",
    "Features/SystemAudioTranslationView.swift",
]

PLIST = "App/Info.plist"
ASSETS = "Resources/Assets.xcassets"
ASSETS_NAME = Path(ASSETS).name

# 内置模型目录：作为 folder reference 整体拷进 bundle（bundle 内目录名 Marian）
MODELS = "Resources/Models/Marian"
MODELS_NAME = "Marian"

PRODUCT = "RTranslatoriOS.app"

# ---- 广播扩展 target ----
# 免费证书不支持 App Groups，所以扩展和主 App 之间不再用共享容器，
# 改成 127.0.0.1 的 TCP（AudioSocket.swift），两边各编一份。
EXT_NAME = "BroadcastExtension"
EXT_PRODUCT = f"{EXT_NAME}.appex"
EXT_DIR = "BroadcastExtension"
EXT_OWN_SOURCES = [f"{EXT_DIR}/SampleHandler.swift"]
EXT_SHARED_SOURCES = [
    "Core/SystemAudio/AudioSocket.swift",
    "Core/SystemAudio/DarwinNotifications.swift",
]
EXT_PLIST = f"{EXT_DIR}/Info.plist"
EXT_ENTITLEMENTS = f"{EXT_DIR}/{EXT_NAME}.entitlements"


def oid(key: str) -> str:
    return hashlib.md5(key.encode("utf-8")).hexdigest()[:24].upper()


ids = {
    "project": oid("project"),
    "target": oid("target:app"),
    "main_group": oid("group:root"),
    "app_group": oid("group:app"),
    "core_group": oid("group:core"),
    "features_group": oid("group:features"),
    "resources_group": oid("group:resources"),
    "products_group": oid("group:products"),
    "product_ref": oid("file:product"),
    "phase_sources": oid("phase:sources"),
    "phase_frameworks": oid("phase:frameworks"),
    "phase_resources": oid("phase:resources"),
    "configlist_project": oid("configlist:project"),
    "configlist_target": oid("configlist:target"),
    "config_project_debug": oid("config:project:debug"),
    "config_project_release": oid("config:project:release"),
    "config_target_debug": oid("config:target:debug"),
    "config_target_release": oid("config:target:release"),
    # 扩展
    "ext_target": oid("target:ext"),
    "ext_group": oid("group:ext"),
    "ext_product_ref": oid("file:product:ext"),
    "ext_plist_ref": oid("file:" + EXT_PLIST),
    "ext_entitlements_ref": oid("file:" + EXT_ENTITLEMENTS),
    "ext_phase_sources": oid("phase:ext:sources"),
    "ext_phase_frameworks": oid("phase:ext:frameworks"),
    "ext_phase_resources": oid("phase:ext:resources"),
    "ext_configlist": oid("configlist:ext"),
    "ext_config_debug": oid("config:ext:debug"),
    "ext_config_release": oid("config:ext:release"),
    "phase_embed_ext": oid("phase:embed-ext"),
    "build_embed_ext": oid("build:embed:ext"),
    "ext_dependency": oid("dep:ext"),
    "ext_proxy": oid("proxy:ext"),
}

# 扩展 target 自己的源文件（SampleHandler.swift）与两个共用文件各生成一份 BuildFile
ext_own_build_files = [(p, oid("build:ext:" + p), oid("file:" + p)) for p in EXT_OWN_SOURCES]
ext_shared_build_files = [(p, oid("build:ext:" + p), oid("file:" + p)) for p in EXT_SHARED_SOURCES]

source_build_files = [(p, oid("build:" + p), oid("file:" + p)) for p in SOURCES]
plist_ref = oid("file:" + PLIST)
assets_ref = oid("file:" + ASSETS)
assets_build = oid("build:" + ASSETS)
models_ref = oid("file:" + MODELS)
models_build = oid("build:" + MODELS)


def q(s: str) -> str:
    return f'"{s}"'


def ref_path(path: str) -> str:
    """文件引用路径相对于其所在 Group。"""
    if path.startswith("Core/ORT/"):
        return "ORT/" + Path(path).name  # 相对 Core group 的子目录
    if path.startswith("Core/SystemAudio/"):
        return "SystemAudio/" + Path(path).name
    if path.startswith("Core/") or path.startswith("Features/") or path.startswith("Resources/"):
        return Path(path).name
    return path


# 按路径前缀分组，避免手工维护切片索引
core_files = [t for t in source_build_files if t[0].startswith("Core/")]
feature_files = [t for t in source_build_files if t[0].startswith("Features/")]
app_files = [t for t in source_build_files if t[0].startswith("App/")]


def build_file_line(comment: str, bid: str, fid_: str) -> str:
    name = Path(comment).name
    return f'\t\t{bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {fid_} /* {name} */; }};'


lines = []
lines.append("// !$*UTF8*$!")
lines.append("{")
lines.append("\tarchiveVersion = 1;")
lines.append("\tclasses = {")
lines.append("\t};")
lines.append("\tobjectVersion = 56;")
lines.append("\tobjects = {")

# PBXBuildFile
lines.append("")
lines.append("/* Begin PBXBuildFile section */")
for path, bid, fid_ in source_build_files:
    lines.append(build_file_line(path, bid, fid_))
lines.append(f'\t\t{assets_build} /* Assets.xcassets in Resources */ = {{isa = PBXBuildFile; fileRef = {assets_ref} /* Assets.xcassets */; }};')
lines.append(f'\t\t{models_build} /* Marian in Resources */ = {{isa = PBXBuildFile; fileRef = {models_ref} /* Marian */; }};')
for path, bid, fid_ in ext_own_build_files + ext_shared_build_files:
    name = Path(path).name
    lines.append(f'\t\t{bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {fid_} /* {name} */; }};')
lines.append(
    f'\t\t{ids["build_embed_ext"]} /* {EXT_PRODUCT} in Embed App Extensions */ = '
    f'{{isa = PBXBuildFile; fileRef = {ids["ext_product_ref"]} /* {EXT_PRODUCT} */; '
    f'settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};'
)
lines.append("/* End PBXBuildFile section */")

# PBXFileReference
lines.append("")
lines.append("/* Begin PBXFileReference section */")
for path, _, fid_ in source_build_files:
    name = Path(path).name
    lines.append(
        f'\t\t{fid_} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; '
        f'path = "{ref_path(path)}"; sourceTree = "<group>"; }};'
    )
lines.append(
    f'\t\t{plist_ref} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; '
    f'path = "{PLIST}"; sourceTree = "<group>"; }};'
)
lines.append(
    f'\t\t{assets_ref} /* Assets.xcassets */ = {{isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; '
    f'path = "{ASSETS_NAME}"; sourceTree = "<group>"; }};'
)
lines.append(
    f'\t\t{models_ref} /* Marian */ = {{isa = PBXFileReference; lastKnownFileType = folder; '
    f'name = {MODELS_NAME}; path = "Models/Marian"; sourceTree = "<group>"; }};'
)
lines.append(
    f'\t\t{ids["product_ref"]} /* {PRODUCT} */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; '
    f'includeInIndex = 0; path = {PRODUCT}; sourceTree = BUILT_PRODUCTS_DIR; }};'
)
# 扩展的文件引用
lines.append(
    f'\t\t{ids["ext_product_ref"]} /* {EXT_PRODUCT} */ = {{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; '
    f'includeInIndex = 0; path = {EXT_PRODUCT}; sourceTree = BUILT_PRODUCTS_DIR; }};'
)
lines.append(
    f'\t\t{ext_own_build_files[0][2]} /* SampleHandler.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; '
    f'path = SampleHandler.swift; sourceTree = "<group>"; }};'
)
lines.append(
    f'\t\t{ids["ext_plist_ref"]} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; '
    f'path = Info.plist; sourceTree = "<group>"; }};'
)
lines.append(
    f'\t\t{ids["ext_entitlements_ref"]} /* {EXT_NAME}.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; '
    f'path = {EXT_NAME}.entitlements; sourceTree = "<group>"; }};'
)
lines.append("/* End PBXFileReference section */")

# PBXFrameworksBuildPhase
lines.append("")
lines.append("/* Begin PBXFrameworksBuildPhase section */")
lines.append(
    f'\t\t{ids["phase_frameworks"]} /* Frameworks */ = {{\n'
    f'\t\t\tisa = PBXFrameworksBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tfiles = (\n'
    f'\t\t\t);\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["ext_phase_frameworks"]} /* Frameworks */ = {{\n'
    f'\t\t\tisa = PBXFrameworksBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tfiles = (\n'
    f'\t\t\t);\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append("/* End PBXFrameworksBuildPhase section */")

# PBXGroup
lines.append("")
lines.append("/* Begin PBXGroup section */")
lines.append(
    f'\t\t{ids["main_group"]} = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    f'\t\t\t\t{ids["app_group"]} /* App */,\n'
    f'\t\t\t\t{ids["ext_group"]} /* {EXT_NAME} */,\n'
    f'\t\t\t\t{ids["products_group"]} /* Products */,\n'
    f'\t\t\t);\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["app_group"]} /* RTranslatoriOS */ = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    f'\t\t\t\t{ids["core_group"]} /* Core */,\n'
    f'\t\t\t\t{ids["features_group"]} /* Features */,\n'
    f'\t\t\t\t{ids["resources_group"]} /* Resources */,\n'
    f'\t\t\t\t{plist_ref} /* Info.plist */,\n'
    f'\t\t\t\t{source_build_files[0][2]} /* RTranslatoriOSApp.swift */,\n'
    f'\t\t\t\t{source_build_files[1][2]} /* ContentView.swift */,\n'
    f'\t\t\t);\n'
    f'\t\t\tpath = RTranslatoriOS;\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["core_group"]} /* Core */ = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    + "".join(f'\t\t\t\t{t[2]} /* {Path(t[0]).name} */,\n' for t in core_files)
    + f'\t\t\t);\n'
    f'\t\t\tpath = Core;\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["features_group"]} /* Features */ = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    + "".join(f'\t\t\t\t{t[2]} /* {Path(t[0]).name} */,\n' for t in feature_files)
    + f'\t\t\t);\n'
    f'\t\t\tpath = Features;\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["resources_group"]} /* Resources */ = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    f'\t\t\t\t{assets_ref} /* Assets.xcassets */,\n'
    f'\t\t\t\t{models_ref} /* Marian */,\n'
    f'\t\t\t);\n'
    f'\t\t\tpath = Resources;\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["products_group"]} /* Products */ = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    f'\t\t\t\t{ids["product_ref"]} /* {PRODUCT} */,\n'
    f'\t\t\t\t{ids["ext_product_ref"]} /* {EXT_PRODUCT} */,\n'
    f'\t\t\t);\n'
    f'\t\t\tname = Products;\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["ext_group"]} /* {EXT_NAME} */ = {{\n'
    f'\t\t\tisa = PBXGroup;\n'
    f'\t\t\tchildren = (\n'
    f'\t\t\t\t{ext_own_build_files[0][2]} /* SampleHandler.swift */,\n'
    f'\t\t\t\t{ids["ext_plist_ref"]} /* Info.plist */,\n'
    f'\t\t\t\t{ids["ext_entitlements_ref"]} /* {EXT_NAME}.entitlements */,\n'
    f'\t\t\t);\n'
    f'\t\t\tpath = {EXT_DIR};\n'
    f'\t\t\tsourceTree = "<group>";\n'
    f'\t\t}};'
)
lines.append("/* End PBXGroup section */")

# PBXNativeTarget
lines.append("")
lines.append("/* Begin PBXNativeTarget section */")
lines.append(
    f'\t\t{ids["target"]} /* RTranslatoriOS */ = {{\n'
    f'\t\t\tisa = PBXNativeTarget;\n'
    f'\t\t\tbuildConfigurationList = {ids["configlist_target"]} /* Build configuration list for PBXNativeTarget "RTranslatoriOS" */;\n'
    f'\t\t\tbuildPhases = (\n'
    f'\t\t\t\t{ids["phase_sources"]} /* Sources */,\n'
    f'\t\t\t\t{ids["phase_frameworks"]} /* Frameworks */,\n'
    f'\t\t\t\t{ids["phase_resources"]} /* Resources */,\n'
    f'\t\t\t\t{ids["phase_embed_ext"]} /* Embed App Extensions */,\n'
    f'\t\t\t);\n'
    f'\t\t\tbuildRules = (\n'
    f'\t\t\t);\n'
    f'\t\t\tdependencies = (\n'
    f'\t\t\t\t{ids["ext_dependency"]} /* PBXTargetDependency */,\n'
    f'\t\t\t);\n'
    f'\t\t\tname = RTranslatoriOS;\n'
    f'\t\t\tproductName = RTranslatoriOS;\n'
    f'\t\t\tproductReference = {ids["product_ref"]} /* {PRODUCT} */;\n'
    f'\t\t\tproductType = "com.apple.product-type.application";\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["ext_target"]} /* {EXT_NAME} */ = {{\n'
    f'\t\t\tisa = PBXNativeTarget;\n'
    f'\t\t\tbuildConfigurationList = {ids["ext_configlist"]} /* Build configuration list for PBXNativeTarget "{EXT_NAME}" */;\n'
    f'\t\t\tbuildPhases = (\n'
    f'\t\t\t\t{ids["ext_phase_sources"]} /* Sources */,\n'
    f'\t\t\t\t{ids["ext_phase_frameworks"]} /* Frameworks */,\n'
    f'\t\t\t\t{ids["ext_phase_resources"]} /* Resources */,\n'
    f'\t\t\t);\n'
    f'\t\t\tbuildRules = (\n'
    f'\t\t\t);\n'
    f'\t\t\tdependencies = (\n'
    f'\t\t\t);\n'
    f'\t\t\tname = {EXT_NAME};\n'
    f'\t\t\tproductName = {EXT_NAME};\n'
    f'\t\t\tproductReference = {ids["ext_product_ref"]} /* {EXT_PRODUCT} */;\n'
    f'\t\t\tproductType = "com.apple.product-type.app-extension";\n'
    f'\t\t}};'
)
lines.append("/* End PBXNativeTarget section */")

# PBXCopyFilesBuildPhase（把 appex 嵌进 App 的 PlugIns）
lines.append("")
lines.append("/* Begin PBXCopyFilesBuildPhase section */")
lines.append(
    f'\t\t{ids["phase_embed_ext"]} /* Embed App Extensions */ = {{\n'
    f'\t\t\tisa = PBXCopyFilesBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tdstPath = "";\n'
    f'\t\t\tdstSubfolderSpec = 13;\n'
    f'\t\t\tfiles = (\n'
    f'\t\t\t\t{ids["build_embed_ext"]} /* {EXT_PRODUCT} in Embed App Extensions */,\n'
    f'\t\t\t);\n'
    f'\t\t\tname = "Embed App Extensions";\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append("/* End PBXCopyFilesBuildPhase section */")

# PBXContainerItemProxy + PBXTargetDependency（App 依赖扩展先构建）
lines.append("")
lines.append("/* Begin PBXContainerItemProxy section */")
lines.append(
    f'\t\t{ids["ext_proxy"]} /* PBXContainerItemProxy */ = {{\n'
    f'\t\t\tisa = PBXContainerItemProxy;\n'
    f'\t\t\tcontainerPortal = {ids["project"]} /* Project object */;\n'
    f'\t\t\tproxyType = 1;\n'
    f'\t\t\tremoteGlobalIDString = {ids["ext_target"]};\n'
    f'\t\t\tremoteInfo = {EXT_NAME};\n'
    f'\t\t}};'
)
lines.append("/* End PBXContainerItemProxy section */")

lines.append("")
lines.append("/* Begin PBXTargetDependency section */")
lines.append(
    f'\t\t{ids["ext_dependency"]} /* PBXTargetDependency */ = {{\n'
    f'\t\t\tisa = PBXTargetDependency;\n'
    f'\t\t\ttarget = {ids["ext_target"]} /* {EXT_NAME} */;\n'
    f'\t\t\ttargetProxy = {ids["ext_proxy"]} /* PBXContainerItemProxy */;\n'
    f'\t\t}};'
)
lines.append("/* End PBXTargetDependency section */")

# PBXProject
lines.append("")
lines.append("/* Begin PBXProject section */")
lines.append(
    f'\t\t{ids["project"]} /* Project object */ = {{\n'
    f'\t\t\tisa = PBXProject;\n'
    f'\t\t\tattributes = {{\n'
    f'\t\t\t\tBuildIndependentTargetsInParallel = 1;\n'
    f'\t\t\t\tLastSwiftUpdateCheck = 1500;\n'
    f'\t\t\t\tLastUpgradeCheck = 1500;\n'
    f'\t\t\t\tTargetAttributes = {{\n'
    f'\t\t\t\t\t{ids["target"]} = {{\n'
    f'\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;\n'
    f'\t\t\t\t\t}};\n'
    f'\t\t\t\t\t{ids["ext_target"]} = {{\n'
    f'\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;\n'
    f'\t\t\t\t\t}};\n'
    f'\t\t\t\t}};\n'
    f'\t\t\t}};\n'
    f'\t\t\tbuildConfigurationList = {ids["configlist_project"]} /* Build configuration list for PBXProject "RTranslatoriOS" */;\n'
    f'\t\t\tcompatibilityVersion = "Xcode 14.0";\n'
    f'\t\t\tdevelopmentRegion = en;\n'
    f'\t\t\thasScannedForEncodings = 0;\n'
    f'\t\t\tknownRegions = (\n'
    f'\t\t\t\ten,\n'
    f'\t\t\t\tBase,\n'
    f'\t\t\t);\n'
    f'\t\t\tmainGroup = {ids["main_group"]};\n'
    f'\t\t\tproductRefGroup = {ids["products_group"]} /* Products */;\n'
    f'\t\t\tprojectDirPath = "";\n'
    f'\t\t\tprojectRoot = "";\n'
    f'\t\t\ttargets = (\n'
    f'\t\t\t\t{ids["target"]} /* RTranslatoriOS */,\n'
    f'\t\t\t\t{ids["ext_target"]} /* {EXT_NAME} */,\n'
    f'\t\t\t);\n'
    f'\t\t}};'
)
lines.append("/* End PBXProject section */")

# PBXResourcesBuildPhase
lines.append("")
lines.append("/* Begin PBXResourcesBuildPhase section */")
lines.append(
    f'\t\t{ids["phase_resources"]} /* Resources */ = {{\n'
    f'\t\t\tisa = PBXResourcesBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tfiles = (\n'
    f'\t\t\t\t{assets_build} /* Assets.xcassets in Resources */,\n'
    f'\t\t\t\t{models_build} /* Marian in Resources */,\n'
    f'\t\t\t);\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["ext_phase_resources"]} /* Resources */ = {{\n'
    f'\t\t\tisa = PBXResourcesBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tfiles = (\n'
    f'\t\t\t);\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append("/* End PBXResourcesBuildPhase section */")

# PBXSourcesBuildPhase
lines.append("")
lines.append("/* Begin PBXSourcesBuildPhase section */")
lines.append(
    f'\t\t{ids["phase_sources"]} /* Sources */ = {{\n'
    f'\t\t\tisa = PBXSourcesBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tfiles = (\n'
    + "".join(f'\t\t\t\t{t[1]} /* {Path(t[0]).name} in Sources */,\n' for t in source_build_files)
    + f'\t\t\t);\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["ext_phase_sources"]} /* Sources */ = {{\n'
    f'\t\t\tisa = PBXSourcesBuildPhase;\n'
    f'\t\t\tbuildActionMask = 2147483647;\n'
    f'\t\t\tfiles = (\n'
    + "".join(f'\t\t\t\t{t[1]} /* {Path(t[0]).name} in Sources */,\n' for t in ext_own_build_files + ext_shared_build_files)
    + f'\t\t\t);\n'
    f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n'
    f'\t\t}};'
)
lines.append("/* End PBXSourcesBuildPhase section */")

# XCBuildConfiguration
lines.append("")
lines.append("/* Begin XCBuildConfiguration section */")

common_project = [
    ("ALWAYS_SEARCH_USER_PATHS", "NO"),
    ("CLANG_ANALYZER_NONNULL", "YES"),
    ("CLANG_ENABLE_MODULES", "YES"),
    ("CLANG_ENABLE_OBJC_ARC", "YES"),
    ("CLANG_WARN_DOCUMENTATION_COMMENTS", "YES"),
    ("COPY_PHASE_STRIP", "NO"),
    ("ENABLE_STRICT_OBJC_MSGSEND", "YES"),
    ("GCC_C_LANGUAGE_STANDARD", "gnu17"),
    ("GCC_NO_COMMON_BLOCKS", "YES"),
    ("IPHONEOS_DEPLOYMENT_TARGET", "18.0"),
    # 主 App 用 $(RTR_BUNDLE_ID)，扩展用 $(RTR_BUNDLE_ID).BroadcastExtension。
    # 这样改包名时只要覆盖 RTR_BUNDLE_ID 一个变量，扩展的 id 前缀不会和主 App 对不上
    # （直接覆盖 PRODUCT_BUNDLE_IDENTIFIER 会同时改到扩展，导致两者重名）。
    ("RTR_BUNDLE_ID", "com.rtranslator.ios"),
    ("MTL_ENABLE_DEBUG_INFO", "NO"),
    ("SDKROOT", "iphoneos"),
    ("SWIFT_STRICT_CONCURRENCY", "minimal"),
]
debug_project_extra = [
    ("DEBUG_INFORMATION_FORMAT", "dwarf"),
    ("ENABLE_TESTABILITY", "YES"),
    ("GCC_DYNAMIC_NO_PIC", "NO"),
    ("GCC_OPTIMIZATION_LEVEL", "0"),
    ("GCC_PREPROCESSOR_DEFINITIONS", '(\n\t\t\t\t\t"DEBUG=1",\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t)'),
    ("MTL_ENABLE_DEBUG_INFO", "INCLUDE_SOURCE"),
    ("ONLY_ACTIVE_ARCH", "YES"),
    ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "DEBUG"),
    ("SWIFT_OPTIMIZATION_LEVEL", '"-Onone"'),
]
release_project_extra = [
    ("DEBUG_INFORMATION_FORMAT", '"dwarf-with-dsym"'),
    ("ENABLE_NS_ASSERTIONS", "NO"),
    ("SWIFT_COMPILATION_MODE", "wholemodule"),
    ("SWIFT_OPTIMIZATION_LEVEL", '"-O"'),
    ("VALIDATE_PRODUCT", "YES"),
]

target_common = [
    ("CODE_SIGN_STYLE", "Automatic"),
    ("CURRENT_PROJECT_VERSION", "1"),
    ("GENERATE_INFOPLIST_FILE", "NO"),
    ("INFOPLIST_FILE", '"RTranslatoriOS/App/Info.plist"'),
    ("LD_RUNPATH_SEARCH_PATHS", '(\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t\t"@executable_path/Frameworks",\n\t\t\t\t)'),
    ("MARKETING_VERSION", "0.1.0"),
    ("PRODUCT_BUNDLE_IDENTIFIER", '"$(RTR_BUNDLE_ID)"'),
    ("PRODUCT_NAME", '"$(TARGET_NAME)"'),
    ("SWIFT_EMIT_LOC_STRINGS", "YES"),
    ("SWIFT_VERSION", "5.10"),
    ("TARGETED_DEVICE_FAMILY", '"1,2"'),
    # ONNX Runtime C API 桥接
    ("SWIFT_OBJC_BRIDGING_HEADER", '"RTranslatoriOS/Core/Bridge/RTranslatoriOS-Bridging-Header.h"'),
    ("CODE_SIGN_ENTITLEMENTS", '"RTranslatoriOS/Resources/RTranslatoriOS.entitlements"'),
    ("HEADER_SEARCH_PATHS", '(\n\t\t\t\t\t"$(SRCROOT)/RTranslatoriOS/Core/Bridge",\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t)'),
    ("LIBRARY_SEARCH_PATHS", '(\n\t\t\t\t\t"$(SRCROOT)/ThirdParty/onnxruntime",\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t)'),
    ("OTHER_LDFLAGS", '(\n\t\t\t\t\t"-lonnxruntime",\n\t\t\t\t\t"-lc++",\n\t\t\t\t\t"-lz",\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t)'),
]


ext_common = [
    ("APPLICATION_EXTENSION_API_ONLY", "YES"),
    ("CODE_SIGN_STYLE", "Automatic"),
    ("CODE_SIGN_ENTITLEMENTS", f'"{EXT_ENTITLEMENTS}"'),
    ("CURRENT_PROJECT_VERSION", "1"),
    ("GENERATE_INFOPLIST_FILE", "NO"),
    ("INFOPLIST_FILE", f'"{EXT_PLIST}"'),
    ("LD_RUNPATH_SEARCH_PATHS", '(\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t\t"@executable_path/Frameworks",\n\t\t\t\t\t"@executable_path/../../Frameworks",\n\t\t\t\t)'),
    ("MARKETING_VERSION", "0.1.0"),
    ("PRODUCT_BUNDLE_IDENTIFIER", f'"$(RTR_BUNDLE_ID).{EXT_NAME}"'),
    ("PRODUCT_NAME", '"$(TARGET_NAME)"'),
    ("SKIP_INSTALL", "YES"),
    ("SWIFT_VERSION", "5.10"),
    ("TARGETED_DEVICE_FAMILY", '"1,2"'),
]


def config_block(cid: str, name: str, values) -> None:
    lines.append(f'\t\t{cid} /* {name} */ = {{')
    lines.append("\t\t\tisa = XCBuildConfiguration;")
    lines.append("\t\t\tbuildSettings = {")
    for key, value in values:
        lines.append(f"\t\t\t\t{key} = {value};")
    lines.append("\t\t\t};")
    lines.append(f'\t\t\tname = {name};')
    lines.append("\t\t};")


config_block(ids["config_project_debug"], "Debug", common_project + debug_project_extra)
config_block(ids["config_project_release"], "Release", common_project + release_project_extra)
config_block(ids["config_target_debug"], "Debug", target_common)
config_block(ids["config_target_release"], "Release", target_common)
config_block(ids["ext_config_debug"], "Debug", ext_common)
config_block(ids["ext_config_release"], "Release", ext_common)
lines.append("/* End XCBuildConfiguration section */")

# XCConfigurationList
lines.append("")
lines.append("/* Begin XCConfigurationList section */")
lines.append(
    f'\t\t{ids["configlist_project"]} /* Build configuration list for PBXProject "RTranslatoriOS" */ = {{\n'
    f'\t\t\tisa = XCConfigurationList;\n'
    f'\t\t\tbuildConfigurations = (\n'
    f'\t\t\t\t{ids["config_project_debug"]} /* Debug */,\n'
    f'\t\t\t\t{ids["config_project_release"]} /* Release */,\n'
    f'\t\t\t);\n'
    f'\t\t\tdefaultConfigurationIsVisible = 0;\n'
    f'\t\t\tdefaultConfigurationName = Release;\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["configlist_target"]} /* Build configuration list for PBXNativeTarget "RTranslatoriOS" */ = {{\n'
    f'\t\t\tisa = XCConfigurationList;\n'
    f'\t\t\tbuildConfigurations = (\n'
    f'\t\t\t\t{ids["config_target_debug"]} /* Debug */,\n'
    f'\t\t\t\t{ids["config_target_release"]} /* Release */,\n'
    f'\t\t\t);\n'
    f'\t\t\tdefaultConfigurationIsVisible = 0;\n'
    f'\t\t\tdefaultConfigurationName = Release;\n'
    f'\t\t}};'
)
lines.append(
    f'\t\t{ids["ext_configlist"]} /* Build configuration list for PBXNativeTarget "{EXT_NAME}" */ = {{\n'
    f'\t\t\tisa = XCConfigurationList;\n'
    f'\t\t\tbuildConfigurations = (\n'
    f'\t\t\t\t{ids["ext_config_debug"]} /* Debug */,\n'
    f'\t\t\t\t{ids["ext_config_release"]} /* Release */,\n'
    f'\t\t\t);\n'
    f'\t\t\tdefaultConfigurationIsVisible = 0;\n'
    f'\t\t\tdefaultConfigurationName = Release;\n'
    f'\t\t}};'
)
lines.append("/* End XCConfigurationList section */")

lines.append("\t};")
lines.append(f'\trootObject = {ids["project"]} /* Project object */;')
lines.append("}")

OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"Generated: {OUT}")
