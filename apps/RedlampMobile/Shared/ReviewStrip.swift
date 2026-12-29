import RedlampDocument
import SwiftUI

/// Keep a single row of thumb-size targets outside the photograph even in compact landscape.
struct ReviewStrip: View {
    let session: PhotoSession
    @Binding var editing: Bool

    var body: some View {
        HStack(spacing: 0) {
            step(-1, "上一张", "chevron.left")
            if !editing {
                Menu {
                    ForEach(0 ... 5, id: \.self) { stars in
                        Button(stars == 0 ? "清除星级" : "\(stars) 星") { session.judge(rating: stars) }
                    }
                } label: {
                    let stars = session.document.metadata?.rating ?? 0
                    HStack(spacing: 2) {
                        Image(systemName: stars == 0 ? "star" : "star.fill")
                        Text("\(stars)").monospacedDigit()
                    }.frame(width: 48, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("星级").accessibilityValue("\(session.document.metadata?.rating ?? 0) 星")
                .menuStyle(.borderlessButton)
                flag(.pick, "留用", "flag", .green)
                flag(.reject, "拒绝", "xmark.circle", .red)
            } else {
                Text("\(session.position + 1) / \(session.photos.count)")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, 12)
            }
            Button { editing.toggle() } label: {
                Label(editing ? "选片" : "编辑", systemImage: editing ? "photo.stack" : "slider.horizontal.3")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            step(1, "下一张", "chevron.right")
        }
        .labelStyle(.iconOnly).buttonStyle(.plain)
        .padding(.horizontal, 6).glassEffect()
    }

    private func step(_ offset: Int, _ title: String, _ symbol: String) -> some View {
        Button {
            let target = session.position + offset
            Task { await session.select(target) }
        } label: {
            Label(title, systemImage: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(!session.photos.indices.contains(session.position + offset))
    }

    private func flag(_ flag: PhotoFlag, _ title: String, _ symbol: String, _ tint: Color) -> some View {
        let active = session.document.metadata?.flag == flag
        return Button { session.toggle(flag) } label: {
            Label(title, systemImage: active ? symbol + ".fill" : symbol)
                .foregroundStyle(active ? tint : Color.primary)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityValue(active ? "已选" : "未选")
    }
}
