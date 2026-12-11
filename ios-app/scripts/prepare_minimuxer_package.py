#!/usr/bin/env python3
from pathlib import Path


# AltSign and RemotePairingKit export identically named OpenSSL targets.
def replace_once(path: Path, old: str, new: str) -> None:
    content = path.read_text(encoding="utf-8")
    if content.count(old) != 1:
        raise ValueError(f"Expected one patch target in {path}")
    path.write_text(content.replace(old, new, 1), encoding="utf-8")


def main() -> None:
    package_root = Path(__file__).resolve().parents[1] / "Dependencies" / "minimuxer"

    replace_once(
        package_root / "Package.swift",
        '                .product(name: "LibimobiledeviceGateway", package: "DeviceGateway"),\n',
        "",
    )

    gateway_manifest = package_root / "DeviceGateway" / "Package.swift"
    replace_once(
        gateway_manifest,
        '''        .library(
            name: "LibimobiledeviceGateway",
            targets: ["LibimobiledeviceGateway"]
        ),
        .library(
            name: "LibimobiledeviceGateway-Dynamic",
            type: .dynamic,
            targets: ["LibimobiledeviceGateway"]
        )
''',
        "",
    )
    replace_once(
        gateway_manifest,
        '''        .package(path: "../Common"),
        .package(url: "https://github.com/mahee96/RemotePairingKit.git", branch: "main")
//        .package(path: "../../../../local/RemotePairingKit")
''',
        '''        .package(path: "../Common")
''',
    )
    replace_once(
        gateway_manifest,
        '''        .binaryTarget(
            name: "libimobiledevice",
            url: "https://github.com/SideStore/libimobiledevice-xcframework/releases/download/1.4.0-ss-0f88f7b/libimobiledevice.xcframework.zip#DeviceGateway",
            checksum: "7ccbdd56b074807461fc43d2e32ba92f20df2501a6c14cf9f64a917e7f3fe6e7"
        ),
//         .binaryTarget(
//             name: "libimobiledevice",
//             path: "../../../../local/libimobiledevice-xcframework/libs/libimobiledevice.xcframework"
//         ),

''',
        "",
    )
    replace_once(
        gateway_manifest,
        '''        // Dynamic Libimobiledevice Target
        .target(
            name: "LibimobiledeviceGateway",
            dependencies: [
                "DeviceGatewayAPI",
                .product(name: "MinimuxerCommon", package: "Common"),
                "libimobiledevice",
                .product(name: "OpenSSL",   package: "RemotePairingKit"),
                .product(name: "RPPairing", package: "RemotePairingKit")
            ],
            path: "libimobiledevice"
        )
''',
        "",
    )

    api_source = package_root / "Sources" / "MinimuxerApi.swift"
    replace_once(api_source, "import LibimobiledeviceGateway\n", "")
    replace_once(api_source, "    case libimobiledevice\n", "")
    replace_once(
        api_source,
        '''            case .libimobiledevice:
                return LibimobiledeviceGateway()
''',
        "",
    )


if __name__ == "__main__":
    main()
