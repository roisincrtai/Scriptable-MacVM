import SwiftUI

/// A VM's activity: actions from the app, the CLI and the control socket.
struct ActivityLogView: View {
    @ObservedObject var controller: VMController

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(controller.activity) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(entry.date.formatted(date: .omitted, time: .standard))
                                .foregroundStyle(.secondary)
                            Text(entry.text)
                                .foregroundStyle(entry.isError ? .red : .primary)
                                .textSelection(.enabled)
                        }
                        .font(.system(.caption, design: .monospaced))
                        .id(entry.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
            }
            .onAppear { if let last = controller.activity.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            .onChange(of: controller.activity.count) {
                if let last = controller.activity.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }
}

/// The activity log in a window of its own.
struct ActivityWindow: View {
    @EnvironmentObject private var library: LibraryModel
    let controllerID: String?

    var body: some View {
        if let c = library.controller(controllerID) {
            ActivityLogView(controller: c)
                .padding(8)
                .navigationTitle("\(c.name) — Activity")
                .frame(minWidth: 520, minHeight: 300)
        } else {
            Text("No such VM").frame(minWidth: 520, minHeight: 300)
        }
    }
}
