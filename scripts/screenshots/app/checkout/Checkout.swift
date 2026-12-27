import SwiftUI

struct Item: Identifiable {
    let id = UUID()
    let name: String
    let symbol: String
    let price: Double
    var quantity = 1
    var amount: Double { price * Double(quantity) }
}

struct Order {
    var items = [
        Item(name: "Enamel mug", symbol: "mug.fill", price: 10),
        Item(name: "Logo tee", symbol: "tshirt.fill", price: 15, quantity: 2),
    ]
    /// Percent off the subtotal, 0 to 100.
    var discount = 0.0

    var subtotal: Double { items.reduce(0) { $0 + $1.amount } }
    var saved: Double { discount }
    var total: Double { subtotal - saved }
}

struct CheckoutView: View {
    @State private var order = Order()
    @State private var code = ""
    @State private var isPlaced = false
    @FocusState private var isTyping: Bool

    private func apply() {
        isTyping = false
        withAnimation(.snappy) { order.discount = code.uppercased() == "SAVE25" ? 25 : 0 }
    }

    private func line(_ name: String, _ amount: Double) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(amount, format: .currency(code: "USD")).monospacedDigit()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Your order").font(.system(size: 28, weight: .bold))
            VStack(spacing: 14) {
                ForEach(order.items) { item in
                    HStack(spacing: 12) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 18)).foregroundStyle(.indigo)
                            .frame(width: 42, height: 42)
                            .background(.indigo.opacity(0.12), in: .rect(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).fontWeight(.medium)
                            Text("Quantity \(item.quantity)").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(item.amount, format: .currency(code: "USD")).monospacedDigit()
                    }
                }
            }
            HStack {
                TextField("Discount code", text: $code)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .focused($isTyping).onSubmit(apply)
                Button("Apply", action: apply).controlSize(.large)
            }
            Divider()
            VStack(spacing: 8) {
                line("Subtotal", order.subtotal)
                // Always there, so nothing below it moves when a code is applied.
                line("Discount (\(Int(order.discount))% off)", order.discount > 0 ? -order.saved : 0)
                    .foregroundStyle(order.discount > 0 ? .green : .secondary)
                HStack(alignment: .firstTextBaseline) {
                    Text("Total").font(.title3.bold())
                    Spacer()
                    Text(order.total, format: .currency(code: "USD"))
                        .font(.system(size: 30, weight: .bold)).monospacedDigit().contentTransition(.numericText())
                }
            }
            Button { withAnimation { isPlaced = true } } label: {
                Label(isPlaced ? "Order placed" : "Place order", systemImage: isPlaced ? "checkmark" : "bag")
                    .frame(maxWidth: .infinity).padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).tint(isPlaced ? .green : .indigo)
        }
        .font(.system(size: 15))
        .padding(26)
        .frame(width: 400)
    }
}

@main
struct CheckoutApp: App {
    var body: some Scene {
        Window("Acme Checkout", id: "main") { CheckoutView() }.windowResizability(.contentSize)
    }
}
