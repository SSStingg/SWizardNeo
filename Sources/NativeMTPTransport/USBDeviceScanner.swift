import Foundation
import IOKit
import IOKit.usb

/// 无提权检测 USB 设备在不在（IOKit 枚举）。
public enum USBDeviceScanner {
    /// 枚举注册表查 VID+PID，不打开设备、不弹密码。
    /// 守护进程分离内核驱动后设备仍在注册表里，枚举照样看得到。
    /// 逐个释放 service，不把所有权丢给调用方。
    public static func isDevicePresent(vendorID: UInt16, productID: UInt16) -> Bool {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return false }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        var found = false
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            if registryInt(service: service, key: "idVendor") == Int(vendorID),
               registryInt(service: service, key: "idProduct") == Int(productID) {
                found = true
            }
            IOObjectRelease(service)
            if found { break }
        }
        return found
    }

    private static func registryInt(service: io_service_t, key: String) -> Int {
        let ref = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)
        return (ref?.takeRetainedValue() as? Int) ?? 0
    }
}
