import CastLinkAppCore
import CastLinkPresentation
import Foundation
import XCTest

/// 热点表单打开时要读存着的那一份（名称、密码），读是要等的（钥匙串）。等的工夫里表单已经能填——读完把
/// 表单整个换成存着的，人刚填的字就没了。
final class WiFiFormSlowReadTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let saved = CarWiFiSummary(networkName: "Car-AP-AB12", hasPassword: true)

    /// 读完的时候人还没动过表单：照存着的填上，存着的密码进了密码栏——没改过就没有可存的。
    func testAnUntouchedFormIsFilledWithWhatIsSaved() {
        let opened = WiFiForm()
        let fill = opened.filled(with: saved, password: "12345678", since: opened)
        XCTAssertEqual(fill.form, WiFiForm(networkName: "Car-AP-AB12", password: "12345678"))
        XCTAssertEqual(fill.savedPassword, "12345678")
        let section = chinese.wifiSection(fill.form, saved: saved, savedPassword: fill.savedPassword)
        XCTAssertNil(section.save, "没动过：没有可存的")
    }

    /// 读完之前人已经开始填了：留着他填的，一个字都不换；存着的密码没进密码栏。存的是他填的那一组。
    func testWhatWasTypedWhileTheReadWasPendingIsKept() {
        let opened = WiFiForm()
        var form = opened
        form.networkName = "Car-AP-NEW"
        form.password = "87654321"
        let fill = form.filled(with: saved, password: "12345678", since: opened)
        XCTAssertEqual(fill.form, WiFiForm(networkName: "Car-AP-NEW", password: "87654321"))
        XCTAssertNil(fill.savedPassword, "存着的密码没进密码栏")
        let section = chinese.wifiSection(fill.form, saved: saved, savedPassword: fill.savedPassword)
        XCTAssertEqual(section.save, WiFiSection.Save(networkName: "Car-AP-NEW", password: "87654321"))
    }

    /// 只来得及填了名称的头几个字：也留着。密码栏空着照「没读出来」的老规矩——名称改了，按没有密码的网络算、
    /// 页脚提醒一句；名称接着填成存着的那一个，就是「密码不动」。
    func testAHalfTypedNameIsKeptAndThePasswordFollowsTheOldRule() {
        let opened = WiFiForm()
        var form = opened
        form.networkName = "Car"
        let fill = form.filled(with: saved, password: "12345678", since: opened)
        XCTAssertEqual(fill.form, WiFiForm(networkName: "Car", password: ""))
        XCTAssertNil(fill.savedPassword)

        var finished = fill.form
        finished.networkName = "Car-AP-AB12"
        let section = chinese.wifiSection(finished, saved: saved, savedPassword: fill.savedPassword)
        XCTAssertEqual(section.passwordPlaceholder, "已保存")
        XCTAssertNil(section.save, "名称和存着的一样、密码栏空着：密码不动，没有可存的")
    }

    /// 填了又删回原样的，算没动过：照存着的填。
    func testTypingAndDeletingBackCountsAsUntouched() {
        let opened = WiFiForm()
        var form = opened
        form.networkName = "x"
        form.networkName = ""
        let fill = form.filled(with: saved, password: "12345678", since: opened)
        XCTAssertEqual(fill.form.networkName, "Car-AP-AB12")
        XCTAssertEqual(fill.savedPassword, "12345678")
    }

    /// 这一台没存过、存着的密码这一刻读不出来：表单空着 / 只有名称，密码栏里没有放进去的东西。
    func testNothingSavedOrAnUnreadablePasswordLeavesNoLoadedPassword() {
        let opened = WiFiForm()
        let none = opened.filled(with: nil, password: nil, since: opened)
        XCTAssertEqual(none, WiFiFormFill(form: WiFiForm(), savedPassword: nil))
        let stray = opened.filled(with: nil, password: "12345678", since: opened)
        XCTAssertEqual(stray, WiFiFormFill(form: WiFiForm(), savedPassword: nil), "没有存着的名称：密码也不放")
        let unreadable = opened.filled(with: saved, password: nil, since: opened)
        XCTAssertEqual(
            unreadable, WiFiFormFill(form: WiFiForm(networkName: "Car-AP-AB12"), savedPassword: nil))
    }

    /// 表单为另一台重新打开（同一张表单还开着）：栏里是上一台的，从这一刻算「没动过」——读完换成这一台的。
    func testAFormReopenedForAnotherCarTakesThatCarsRecord() {
        let previous = WiFiForm(networkName: "Car-AP-AB12", password: "12345678")
        let another = CarWiFiSummary(networkName: "Car-AP-CD34", hasPassword: false)
        let fill = previous.filled(with: another, password: "", since: previous)
        XCTAssertEqual(fill, WiFiFormFill(form: WiFiForm(networkName: "Car-AP-CD34"), savedPassword: ""))
    }

    /// 读出来的那一份、往表单里放的结果，打印和 `dump` 都不出名称和密码。
    func testNeitherTheRecordNorTheFillPrintsNamesOrPasswords() {
        let record = CarWiFiOnRecord(summary: saved, password: "12345678")
        let fill = WiFiForm().filled(with: saved, password: "12345678", since: WiFiForm())
        var dumped = ""
        dump(record, to: &dumped)
        dump(fill, to: &dumped)
        for text in ["\(record)", "\(fill)", String(reflecting: record), String(reflecting: fill), dumped] {
            XCTAssertFalse(text.contains("Car-AP-AB12"), text)
            XCTAssertFalse(text.contains("12345678"), text)
        }
    }

    /// 表单那一页怎么接的：读完往表单里放要过「人动没动过」那一关（`WiFiForm.filled`），不是整个换掉；表单为
    /// 另一台重新打开时重读。
    func testTheSheetFillsTheFormOnlyThroughTheRuleAndReloadsWhenReopenedForAnotherCar() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/WiFiEditorSheet.swift"),
            encoding: .utf8)
        let code = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertFalse(
            code.contains("form = WiFiForm(model.carWiFiSummary"), "读完不把表单整个换成存着的那一份")
        XCTAssertTrue(code.contains("form.filled(with:"), "往表单里放要过「人动没动过」那一关")
        XCTAssertTrue(code.contains(".task(id: model.wifiEditorOpening)"), "表单为另一台重新打开时重读")
        XCTAssertTrue(code.contains("await model.carWiFiForEditor()"), "名称和密码一起读，认定是给这一回打开读的")
    }
}
