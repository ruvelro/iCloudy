import SwiftUI
import AppKit

/// What a window shows while iCloudy is locked: the lock and nothing else. It replaces the window's content rather
/// than covering it, so no file name is left underneath for the window's snapshot, Mission Control or VoiceOver.
struct LockView: View {
    let model: AppModel
    @Bindable var lock: AppLock
    /// Configuración and the other small windows get the short form.
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 12 : 18) {
            Image(systemName: "lock.fill")
                .font(.system(size: compact ? 28 : 44, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: compact ? 64 : 96, height: compact ? 64 : 96)
                .background(.quaternary.opacity(0.5), in: Circle())
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text("iCloudy está bloqueado").font(compact ? .title3.weight(.semibold) : .title.weight(.semibold))
                Text("Las transferencias y los reflejos siguen en marcha. Para ver tus archivos, desbloquea con Touch ID o la contraseña del Mac.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
            }
            Button { Task { await lock.unlock() } } label: {
                Label("Desbloquear", systemImage: "touchid").padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .keyboardShortcut(.defaultAction).disabled(lock.authenticating)
            .accessibilityHint("Pide Touch ID o la contraseña del Mac")
            if lock.authenticating { ProgressView().controlSize(.small) }
            if let failure = lock.failure {
                Label(failure, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 380)
            }
            if let refusal = lock.refusal {
                Label(refusal, systemImage: "hand.raised").font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 380)
            }
            if !compact, model.queue.hasActive {
                Label("Hay transferencias en curso", systemImage: "arrow.up.arrow.down").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(compact ? 24 : 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("iCloudy")
        .accessibilityElement(children: .contain)
    }
}

/// A window's content, or the lock in its place while iCloudy is locked.
struct LockGate<Content: View>: View {
    let model: AppModel
    var compact = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        if model.appLock.isLocked { LockView(model: model, lock: model.appLock, compact: compact) } else { content() }
    }
}
