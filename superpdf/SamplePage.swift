import SwiftUI

struct SamplePage: View {
    static let aspectHeight = 11.0 / 8.5
    private static let designWidth: CGFloat = 600
    private static let ink = Color(red: 0.13, green: 0.16, blue: 0.19)
    private static let mutedInk = Color(red: 0.35, green: 0.39, blue: 0.41)
    private static let accent = Color(red: 0.12, green: 0.38, blue: 0.35)

    let width: CGFloat

    var body: some View {
        invoice
            .frame(width: Self.designWidth, height: Self.designWidth * Self.aspectHeight, alignment: .top)
            .background(.white)
            .scaleEffect(width / Self.designWidth, anchor: .topLeading)
            .frame(width: width, height: width * Self.aspectHeight, alignment: .topLeading)
    }

    private var invoice: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Invoice")
                        .font(.system(size: 32, weight: .semibold))
                    Text("INV-2026-014")
                        .foregroundStyle(Self.mutedInk)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text("Northline Design Studio")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Self.accent)
                    Text("18 Linden Court")
                    Text("Berlin, Germany")
                }
            }

            Rectangle()
                .fill(Self.accent)
                .frame(height: 2)

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    heading("BILLED TO")
                    Text("Avery Morgan")
                    Text("Fieldwork Studio")
                    Text("42 Linden Walk")
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    heading("INVOICE DATES")
                    Text("Issued  ·  06 Dec 2026")
                    Text("Due  ·  20 Dec 2026")
                }
            }

            VStack(spacing: 0) {
                lineItem("Description", quantity: "Qty", amount: "Amount")
                    .fontWeight(.semibold)
                    .background(Self.accent.opacity(0.10))
                lineItem("Editorial layout", quantity: "1", amount: "€950.00")
                lineItem("Illustration", quantity: "2", amount: "€360.00")
                lineItem("Production review", quantity: "1", amount: "€140.00")
            }

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    heading("PAYMENT NOTE")
                    Text("Please include the invoice number\nas your payment reference.")
                        .foregroundStyle(Self.mutedInk)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 7) {
                    Text("Subtotal  €1,450.00")
                    Text("Tax  €275.50")
                    Text("Total due  €1,725.50")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Self.accent)
                }
            }
            Spacer(minLength: 0)
            Text("Northline Design Studio")
                .foregroundStyle(Self.mutedInk)
        }
        .padding(36)
        .font(.system(size: 13))
        .foregroundStyle(Self.ink)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .tracking(1)
            .foregroundStyle(Self.mutedInk)
    }

    private func lineItem(_ title: String, quantity: String, amount: String) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(quantity)
                    .frame(width: 42, alignment: .trailing)
                Text(amount)
                    .frame(width: 92, alignment: .trailing)
            }
            .padding(10)
            Rectangle()
                .fill(Self.ink.opacity(0.12))
                .frame(height: 1)
        }
        .monospacedDigit()
    }
}

struct SampleThumbnail: View {
    let page: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Rectangle()
                .fill(accent.opacity(0.7))
                .frame(width: 34 + CGFloat(page) * 4, height: 4)
            ForEach(0..<4) { section in
                VStack(alignment: .leading, spacing: 3) {
                    Rectangle()
                        .fill(accent.opacity(0.30))
                        .frame(width: 24 + CGFloat((page + section) % 4) * 7, height: 2)
                    Rectangle()
                        .fill(.black.opacity(0.14))
                        .frame(height: 1)
                    Rectangle()
                        .fill(.black.opacity(0.10))
                        .frame(width: 35 + CGFloat((page * section) % 5) * 8, height: 1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.white)
    }

    private var accent: Color {
        switch page {
        case 2: .brown
        case 3: .indigo
        case 4: .orange
        case 5: .red
        default: .blue
        }
    }
}
