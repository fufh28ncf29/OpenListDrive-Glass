#!/usr/bin/env python3
"""
Generates a clean, valid, zero-developer-signing OpenListDrive.xcodeproj/project.pbxproj
and shared xcscheme referencing all Swift sources, Info-App.plist, Entitlements,
AppIcon.icns, and local Swift Package products.
"""
import hashlib
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROJ_DIR = os.path.join(ROOT, "OpenListDrive.xcodeproj")
SCHEME_DIR = os.path.join(PROJ_DIR, "xcshareddata", "xcschemes")
os.makedirs(SCHEME_DIR, exist_ok=True)


def oid(seed: str) -> str:
    return hashlib.sha1(seed.encode("utf-8")).hexdigest()[:24].upper()


def list_swift_files(rel_dir: str):
    abs_dir = os.path.join(ROOT, rel_dir)
    found = []
    for dp, _, fns in os.walk(abs_dir):
        for fn in sorted(fns):
            if fn.endswith(".swift"):
                found.append(os.path.relpath(os.path.join(dp, fn), ROOT))
    return sorted(found)


app_sources = list_swift_files("Sources/OpenListDriveApp")
local_products = ["OpenListCore", "OpenListSDK", "OpenListService", "OpenListSyncEngine", "OpenListUpdate"]

ID_PROJECT = oid("project")
ID_MAIN_GROUP = oid("group:main")
ID_PRODUCTS_GROUP = oid("group:products")
ID_APP_GROUP = oid("group:app")
ID_RES_GROUP = oid("group:resources")
ID_ENT_GROUP = oid("group:entitlements")
ID_APP_PRODUCT = oid("product:OpenListDrive.app")
ID_APP_TARGET = oid("target:OpenListDrive")
ID_APP_SOURCES_PHASE = oid("phase:app:sources")
ID_APP_FRAMEWORKS_PHASE = oid("phase:app:frameworks")
ID_APP_RESOURCES_PHASE = oid("phase:app:resources")
ID_PROJ_CFG_LIST = oid("cfglist:project")
ID_PROJ_DEBUG = oid("cfg:project:debug")
ID_PROJ_RELEASE = oid("cfg:project:release")
ID_APP_CFG_LIST = oid("cfglist:app")
ID_APP_DEBUG = oid("cfg:app:debug")
ID_APP_RELEASE = oid("cfg:app:release")
ID_LOCAL_PKG = oid("pkg:local")
ID_ICON_FILEREF = oid("fr:AppIcon.icns")
ID_ICON_BUILDFILE = oid("bf:AppIcon.icns")
ID_APP_INFO_FILEREF = oid("fr:Info-App.plist")
ID_APP_ENT_FILEREF = oid("fr:OpenListDrive.entitlements")

lines = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {};", "\tobjectVersion = 56;", "\tobjects = {"]

lines.append("/* Begin PBXBuildFile section */")
app_bf_ids = []
for rel in app_sources:
    bf, fr = oid("bf:" + rel), oid("fr:" + rel)
    app_bf_ids.append(bf)
    lines.append(f'\t\t{bf} /* {os.path.basename(rel)} in Sources */ = {{isa = PBXBuildFile; fileRef = {fr}; }};')
lines.append(f'\t\t{ID_ICON_BUILDFILE} /* AppIcon.icns in Resources */ = {{isa = PBXBuildFile; fileRef = {ID_ICON_FILEREF}; }};')
app_pkg_bf_ids = []
for prod in local_products:
    bf, pd = oid("bf:app:pkg:" + prod), oid("pkgdep:app:" + prod)
    app_pkg_bf_ids.append(bf)
    lines.append(f'\t\t{bf} /* {prod} in Frameworks */ = {{isa = PBXBuildFile; productRef = {pd}; }};')
lines.append("/* End PBXBuildFile section */")

lines.append("/* Begin PBXFileReference section */")
lines.append(f'\t\t{ID_APP_PRODUCT} /* OpenListDrive.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = OpenListDrive.app; sourceTree = BUILT_PRODUCTS_DIR; }};')
for rel in app_sources:
    lines.append(f'\t\t{oid("fr:" + rel)} /* {os.path.basename(rel)} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{rel}"; sourceTree = SOURCE_ROOT; }};')
lines.append(f'\t\t{ID_ICON_FILEREF} /* AppIcon.icns */ = {{isa = PBXFileReference; lastKnownFileType = image.icns; path = "Resources/AppIcon.icns"; sourceTree = SOURCE_ROOT; }};')
lines.append(f'\t\t{ID_APP_INFO_FILEREF} /* Info-App.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "Resources/Info-App.plist"; sourceTree = SOURCE_ROOT; }};')
lines.append(f'\t\t{ID_APP_ENT_FILEREF} /* OpenListDrive.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = "Entitlements/OpenListDrive.entitlements"; sourceTree = SOURCE_ROOT; }};')
lines.append("/* End PBXFileReference section */")

lines.append("/* Begin PBXFrameworksBuildPhase section */")
lines.append(f'\t\t{ID_APP_FRAMEWORKS_PHASE} /* Frameworks */ = {{ isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (')
for bf in app_pkg_bf_ids:
    lines.append(f'\t\t\t{bf},')
lines.append('\t\t); runOnlyForDeploymentPostprocessing = 0; };')
lines.append("/* End PBXFrameworksBuildPhase section */")

lines.append("/* Begin PBXGroup section */")
lines.append(f'\t\t{ID_MAIN_GROUP} = {{ isa = PBXGroup; children = ({ID_APP_GROUP}, {ID_RES_GROUP}, {ID_ENT_GROUP}, {ID_PRODUCTS_GROUP}); sourceTree = "<group>"; }};')
lines.append(f'\t\t{ID_PRODUCTS_GROUP} = {{ isa = PBXGroup; children = ({ID_APP_PRODUCT}); name = Products; sourceTree = "<group>"; }};')
lines.append(f'\t\t{ID_APP_GROUP} = {{ isa = PBXGroup; children = (')
for rel in app_sources:
    lines.append(f'\t\t\t{oid("fr:" + rel)},')
lines.append('\t\t); name = OpenListDriveApp; sourceTree = "<group>"; };')
lines.append(f'\t\t{ID_RES_GROUP} = {{ isa = PBXGroup; children = ({ID_ICON_FILEREF}, {ID_APP_INFO_FILEREF}); name = Resources; sourceTree = "<group>"; }};')
lines.append(f'\t\t{ID_ENT_GROUP} = {{ isa = PBXGroup; children = ({ID_APP_ENT_FILEREF}); name = Entitlements; sourceTree = "<group>"; }};')
lines.append("/* End PBXGroup section */")

lines.append("/* Begin PBXNativeTarget section */")
lines.append(f'\t\t{ID_APP_TARGET} /* OpenListDrive */ = {{ isa = PBXNativeTarget; buildConfigurationList = {ID_APP_CFG_LIST}; buildPhases = ({ID_APP_SOURCES_PHASE}, {ID_APP_FRAMEWORKS_PHASE}, {ID_APP_RESOURCES_PHASE}); buildRules = (); dependencies = (); name = OpenListDrive; packageProductDependencies = (')
for prod in local_products:
    lines.append(f'\t\t\t{oid("pkgdep:app:" + prod)},')
lines.append(f'\t\t); productName = OpenListDrive; productReference = {ID_APP_PRODUCT}; productType = "com.apple.product-type.application"; }};')
lines.append("/* End PBXNativeTarget section */")

lines.append("/* Begin PBXProject section */")
lines.append(f'\t\t{ID_PROJECT} = {{ isa = PBXProject; attributes = {{ BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 1600; }}; buildConfigurationList = {ID_PROJ_CFG_LIST}; compatibilityVersion = "Xcode 15.0"; developmentRegion = "zh-Hans"; hasScannedForEncodings = 0; knownRegions = ("zh-Hans", en, Base); mainGroup = {ID_MAIN_GROUP}; packageReferences = ({ID_LOCAL_PKG}); productRefGroup = {ID_PRODUCTS_GROUP}; projectDirPath = ""; projectRoot = ""; targets = ({ID_APP_TARGET}); }};')
lines.append("/* End PBXProject section */")

lines.append("/* Begin PBXResourcesBuildPhase section */")
lines.append(f'\t\t{ID_APP_RESOURCES_PHASE} = {{ isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({ID_ICON_BUILDFILE}); runOnlyForDeploymentPostprocessing = 0; }};')
lines.append("/* End PBXResourcesBuildPhase section */")

lines.append("/* Begin PBXSourcesBuildPhase section */")
lines.append(f'\t\t{ID_APP_SOURCES_PHASE} = {{ isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (')
for bf in app_bf_ids:
    lines.append(f'\t\t\t{bf},')
lines.append('\t\t); runOnlyForDeploymentPostprocessing = 0; };')
lines.append("/* End PBXSourcesBuildPhase section */")

def cfg_block(cid, name, settings):
    body = "".join(f'\t\t\t\t{k} = "{v}";\n' for k, v in settings.items())
    return f'\t\t{cid} /* {name} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {{\n{body}\t\t\t}};\n\t\t\tname = {name};\n\t\t}};'

base_proj = {"MACOSX_DEPLOYMENT_TARGET": "14.0", "SDKROOT": "macosx", "SWIFT_VERSION": "6.0", "CODE_SIGN_IDENTITY": "-"}
app_base = {"CODE_SIGN_ENTITLEMENTS": "Entitlements/OpenListDrive.entitlements", "INFOPLIST_FILE": "Resources/Info-App.plist", "PRODUCT_BUNDLE_IDENTIFIER": "io.openlistdrive.app", "PRODUCT_NAME": "$(TARGET_NAME)"}

lines.append("/* Begin XCBuildConfiguration section */")
lines.append(cfg_block(ID_PROJ_DEBUG, "Debug", {**base_proj, "SWIFT_OPTIMIZATION_LEVEL": "-Onone"}))
lines.append(cfg_block(ID_PROJ_RELEASE, "Release", {**base_proj, "SWIFT_OPTIMIZATION_LEVEL": "-O"}))
lines.append(cfg_block(ID_APP_DEBUG, "Debug", app_base))
lines.append(cfg_block(ID_APP_RELEASE, "Release", app_base))
lines.append("/* End XCBuildConfiguration section */")

lines.append("/* Begin XCConfigurationList section */")
lines.append(f'\t\t{ID_PROJ_CFG_LIST} = {{ isa = XCConfigurationList; buildConfigurations = ({ID_PROJ_DEBUG}, {ID_PROJ_RELEASE}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};')
lines.append(f'\t\t{ID_APP_CFG_LIST} = {{ isa = XCConfigurationList; buildConfigurations = ({ID_APP_DEBUG}, {ID_APP_RELEASE}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};')
lines.append("/* End XCConfigurationList section */")

lines.append("/* Begin XCLocalSwiftPackageReference section */")
lines.append(f'\t\t{ID_LOCAL_PKG} = {{ isa = XCLocalSwiftPackageReference; relativePath = .; }};')
lines.append("/* End XCLocalSwiftPackageReference section */")

lines.append("/* Begin XCSwiftPackageProductDependency section */")
for prod in local_products:
    lines.append(f'\t\t{oid("pkgdep:app:" + prod)} = {{ isa = XCSwiftPackageProductDependency; package = {ID_LOCAL_PKG}; productName = {prod}; }};')
lines.append("/* End XCSwiftPackageProductDependency section */")

lines.extend(["\t};", f"\trootObject = {ID_PROJECT};", "}"])

pbx_path = os.path.join(PROJ_DIR, "project.pbxproj")
with open(pbx_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")

scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "1600" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{ID_APP_TARGET}" BuildableName = "OpenListDrive.app" BlueprintName = "OpenListDrive" ReferencedContainer = "container:OpenListDrive.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{ID_APP_TARGET}" BuildableName = "OpenListDrive.app" BlueprintName = "OpenListDrive" ReferencedContainer = "container:OpenListDrive.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"/>
</Scheme>
"""
with open(os.path.join(SCHEME_DIR, "OpenListDrive.xcscheme"), "w", encoding="utf-8") as f:
    f.write(scheme_xml)

print("Generated zero-signing Xcode project:", pbx_path)
