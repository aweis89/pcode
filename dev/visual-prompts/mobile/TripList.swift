import SwiftUI

struct Trip: Identifiable {
    let id: Int
    let place: String
    let dates: String
    let nights: Int
    let isBooked: Bool
}

struct TripList: View {
    let trips: [Trip]
    @State private var opened: Trip?

    var body: some View {
        NavigationStack {
            List(trips) { trip in
                Button { withAnimation(.spring(duration: 0.4, bounce: 0.2)) { opened = trip } } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(trip.place).font(.headline)
                            Text(trip.dates).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(trip.isBooked ? "Booked" : "Draft")
                    }
                }
            }
            .navigationTitle("Trips")
            .sheet(item: $opened) { TripDetails(trip: $0) }
        }
    }
}

struct TripDetails: View {
    let trip: Trip
    var body: some View { Text("\(trip.place), \(trip.nights) nights") }
}
