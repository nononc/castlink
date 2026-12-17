import Foundation

#if os(iOS)
import AVFoundation
#endif

/// 手机这一刻的声音出口里蓝牙音频设备那几个端口。
///
/// 给谁用：实验功能「向手机报告车机蓝牙地址」。上车之后手机的蓝牙音乐、蓝牙通话连的是车机，系统给这种端口的
/// 标识里带着那台设备的蓝牙地址（形如 `AA:BB:CC:DD:EE:FF-tacl`）；控制器在开投那一刻读一次，取出地址、报给
/// 手机（`CastEnvironment.bluetoothAudioPortUIDs`）。这里只管读出来交出去：不记、不留、不往记录里写——地址是
/// 这台设备的标识。
public enum BluetoothAudioPorts {
    /// 这一刻声音出口里蓝牙音乐（A2DP）、蓝牙通话（HFP）那两种端口的标识；出口不在蓝牙上时为空。
    ///
    /// 只看出口：没在录音的会话看不到输入端。低功耗蓝牙的音频设备不算——它的标识是一串编号，不带地址，而且
    /// 车机的蓝牙电话不是这一种。
    public static func currentUIDs() -> [String] {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs
            .filter { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }
            .map(\.uid)
        #else
        return []
        #endif
    }
}
