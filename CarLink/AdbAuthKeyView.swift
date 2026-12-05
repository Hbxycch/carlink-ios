import SwiftUI
import Foundation
import UniformTypeIdentifiers
import UIKit

// MARK: - ADB 工具 · 授权密钥
//
// 有些车机/电视 ROM（例如 TCL 的定制系统）砍掉了「允许调试」的授权弹窗，
// adbd 收到新公钥也不会问人，于是手机永远连不上。
//
// 出路只有一条：让手机用「电脑已经被这台车机信任过的那把私钥」去签名。
// 电脑上 adb 连过这台车机之后，它的公钥就在车机的信任名单里；
// 手机导入同一把私钥后签名，车机比对通过，直接放行——不弹窗。
//
// 电脑上的私钥：~/.android/adbkey（Windows: C:\Users\<你>\.android\adbkey）
// 导入的是 RSA 私钥本体（PKCS#1 / PKCS#8 都认），存在 App 的 Keychain 里。

struct AdbAuthKeyView: View {
    @EnvironmentObject var adb: AdbClient
    @EnvironmentObject var opLog: AdbOpLog

    @State private var pemText = ""
    @State private var importing = false
    @State private var failure: String?
    @State private var toast: String?
    @State private var showImporter = false
    @State private var showHelp = false
    @State private var showFullKey = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                headerCard
                stateCard
                importCard
                publicKeyCard
                resetCard
                tipCard
                if let failure { failureCard(failure) }
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
        .background(CL.page)
        .navigationTitle("授权密钥")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showHelp = true } label: { Image(systemName: "questionmark.circle") }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data, .plainText, .item]) { result in
            handleFile(result)
        }
        .sheet(isPresented: $showHelp) { AdbAuthKeyHelpSheet() }
        .overlay(alignment: .bottom) { toastBar }
    }

    // MARK: 页头

    private var headerCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(CL.blue.opacity(0.12))
                    .frame(width: 34, height: 34)
                Image(systemName: "key.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(CL.blue)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("ADB 授权密钥")
                    .font(.system(size: 13, weight: .semibold))
                Text(isImported ? "已导入电脑密钥 · 无需弹窗" : "本机自生成 · 需要车机点允许")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 13).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(CL.line, lineWidth: 0.8))
    }

    // MARK: 当前状态

    private var stateCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: isImported ? "checkmark.seal.fill" : "iphone")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isImported ? CL.okText : CL.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isImported ? "电脑密钥已就位" : (hasKey ? "本机密钥已就位" : "还没有密钥"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(isImported
                         ? "连接时用电脑的私钥签名，车机已信任这把钥匙时直接放行"
                         : (hasKey ? "连接时这台手机自己签名，车机需要弹窗点「允许」" : "首次连接会自动生成"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            Divider().opacity(0.4)
            row("密钥指纹", fingerprint)
            row("公钥长度", blobLength)
            if isImported {
                row("来源", "电脑 ~/.android/adbkey")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(spacing: 8) {
            Text(k).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(v)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: 导入

    private var importCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("导入电脑 adbkey").font(.system(size: 12, weight: .semibold))
            Text("电脑先用 USB/无线 ADB 连过一次这台车机，它就在信任名单里了。把那把私钥导进来，手机就能免弹窗连接。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                showImporter = true
            } label: {
                HStack {
                    Label("从文件导入", systemImage: "folder")
                    Spacer()
                    Text("~/.android/adbkey")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 11).padding(.vertical, 9)
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 10).fill(CL.blue.opacity(0.10)))

            Text("或直接粘贴私钥内容")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            TextEditor(text: $pemText)
                .font(.system(size: 10, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 96)
                .background(RoundedRectangle(cornerRadius: 10).fill(CL.card))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(CL.line, lineWidth: 0.8))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            Button {
                importPEM(pemText)
            } label: {
                HStack {
                    Text(importing ? "导入中…" : "导入并启用")
                    Spacer()
                    if importing { ProgressView().scaleEffect(0.8) }
                    else { Image(systemName: "arrow.down.circle") }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 11).padding(.vertical, 9)
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 10).fill(canImport ? CL.blue : Color.secondary.opacity(0.35)))
            .disabled(!canImport || importing)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    private var canImport: Bool {
        pemText.contains("PRIVATE KEY")
    }

    // MARK: 公钥

    @ViewBuilder
    private var publicKeyCard: some View {
        if let pub = publicKeyLine {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("本机公钥（adbkey.pub 格式）").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button {
                        UIPasteboard.general.string = pub
                        flash("公钥已复制")
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                }
                Text(showFullKey ? pub : String(pub.prefix(120)) + (pub.count > 120 ? "…" : ""))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if pub.count > 120 {
                    Button {
                        showFullKey.toggle()
                    } label: {
                        Text(showFullKey ? "收起" : "展开全部")
                            .font(.system(size: 10.5))
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
        }
    }

    // MARK: 恢复

    private var resetCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("恢复为本机密钥").font(.system(size: 12, weight: .semibold))
            Text("删除电脑导入的私钥，回到手机自己生成的密钥。这种情况车机必须能弹「允许调试」才行。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                AdbKeyStore.resetToGenerated()
                adb.reloadKey()
                pemText = ""
                failure = nil
                opLog.add("重置 ADB 密钥", detail: "已切回本机生成的密钥")
                flash("已恢复为本机密钥")
            } label: {
                HStack {
                    Text("恢复")
                    Spacer()
                    Image(systemName: "arrow.uturn.backward")
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(isImported ? CL.red : Color.secondary)
                .padding(.horizontal, 11).padding(.vertical, 9)
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 10).fill((isImported ? CL.red : Color.secondary).opacity(0.10)))
            .disabled(!isImported)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.line, lineWidth: 0.8))
    }

    // MARK: 说明

    private var tipCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("什么时候需要它", systemImage: "info.circle")
                .font(.system(size: 12, weight: .semibold))
            Text("1. 车机 ROM 裁掉了授权弹窗（屏幕永远不弹「允许调试」）")
            Text("2. 电脑上 adb 能连、手机怎么试都不行")
            Text("3. 车机只在插 USB 时才认电脑的密钥")
            Text("前提：电脑的 adb 至少成功连过一次这台车机，否则信任名单里没有这把钥匙，导入也没用。")
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.orange.opacity(0.10)))
    }

    private func failureCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("导入失败", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(CL.red)
            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(CL.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CL.red.opacity(0.25), lineWidth: 0.8))
    }

    // MARK: 逻辑

    private var hasKey: Bool { AdbKeyStore.existingKey() != nil }
    private var isImported: Bool { AdbKeyStore.isImported }
    private var fingerprint: String { AdbKeyStore.currentFingerprint() }

    private var blobLength: String {
        guard let key = AdbKeyStore.existingKey(),
              let blob = AdbKeyStore.publicKeyBlob(key) else { return "—" }
        return "\(blob.count) 字节"
    }

    private var publicKeyLine: String? {
        guard let key = AdbKeyStore.existingKey() else { return nil }
        return AdbKeyStore.publicKeyText(key)
    }

    private func handleFile(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let e):
            failure = e.localizedDescription
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    failure = "文件读出来不是文本"
                    return
                }
                pemText = text
                importPEM(text)
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func importPEM(_ text: String) {
        guard !text.isEmpty else { return }
        importing = true
        defer { importing = false }
        do {
            let fp = try AdbKeyStore.importPEM(text)
            adb.reloadKey()
            failure = nil
            opLog.add("导入电脑 ADB 密钥", detail: "指纹 \(fp)")
            flash("已导入，连接时免弹窗")
        } catch {
            failure = error.localizedDescription
            opLog.add("导入电脑 ADB 密钥失败", detail: error.localizedDescription, ok: false)
        }
    }

    private func flash(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            if toast == s { toast = nil }
        }
    }

    private var toastBar: some View {
        Group {
            if let toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 18)
            }
        }
    }
}

struct AdbAuthKeyHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("在电脑上找私钥") {
                    Text("macOS / Linux：~/.android/adbkey")
                    Text("Windows：C:\\Users\\你的用户名\\.android\\adbkey")
                    Text("文件开头是 -----BEGIN PRIVATE KEY-----（PKCS#8）")
                }
                Section("为什么这样就能连上") {
                    Text("ADB 授权的本质是「车机记住一把公钥，握手时用私钥签名验证」。电脑连过一次，私钥对应的公钥就进了车机的信任名单。")
                    Text("手机导入同一把私钥后签出来的签名，车机用同一把公钥验证，必然通过——这一步不需要弹窗，弹窗只是给「陌生公钥」的一次人工确认。")
                    Text("所以：电脑必须先成功连过一次这台车机，否则名单里没有这把钥匙，导入也没用。")
                }
                Section("安全提醒") {
                    Text("adbkey 就是电脑的 ADB 身份凭证，导入 App 等于把这把私钥放进手机。App 把它存在系统 Keychain 里，不上传任何服务器。")
                    Text("共享 adbkey 等于共享这台机器的 ADB 权限，用完建议在电脑上重新生成一对。")
                }
                Section("指纹") {
                    Text("页面上的指纹是公钥的 SHA-256 前 16 位，用来确认导入的是哪一把钥匙。它不是车机里存的那串（车机用的是 SHA-1 全长）。")
                }
            }
            .navigationTitle("授权密钥说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                }
            }
        }
    }
}
