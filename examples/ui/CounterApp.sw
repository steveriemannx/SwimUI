// CounterApp.sw -- the smallest SwiftUI-shaped SwimUI program.
//
//   import SwimUI    declarative views, State, stacks, containers, controls
//   window           390 x 500, borderless
//   run              SWIM_PATH=examples/ui ./bin/Swim run examples/ui/CounterApp.sw
//
// The counter is interactive: the "+" button adds one, "-" removes one, "Reset"
// puts it back to zero and tapping the count card also adds one (a tap on a
// container -- a tap gesture only works on a view that maps to a container).

import SwimUI

// The model: observable state, owned by the app and read by the views.
final class CounterModel {
    let count = State(0)
}

let counterModel = CounterModel()

/// The content of the window: a plain function of the model, like a SwiftUI
/// `body` would be.
func CounterView(_ model: CounterModel) -> View {
    // A ZStack fills the window and centres the card in it.
    ZStack {
        VStack(spacing: 18) {
            Text("SwimUI Counter")
                .font(.headline)
                .foregroundColor(Color.secondary)
            HStack(spacing: 0) {
                Text("\(model.count.value)")
                    .font(size: 72)
                    .bold()
                    .foregroundColor(Color.primary)
                    .layoutGrow(1.0)
                    .multilineTextAlignment(.center)
            }
            .padding(12, 16)
            .frame(width: 200)
            .background(Color.background)
            .cornerRadius(20)
            .onTapGesture {
                model.count.value = model.count.value + 1
            }
            Text("Tap the number to count up")
                .font(.caption)
                .foregroundColor(Color.secondary)
            HStack(spacing: 10) {
                Button("-") {
                    model.count.value = model.count.value - 1
                }
                .buttonStyle(.bordered)
                .frame(width: 56, height: 36)
                Button("+") {
                    model.count.value = model.count.value + 1
                }
                .buttonStyle(.borderedProminent)
                .frame(width: 56, height: 36)
                Button("Reset") {
                    model.count.value = 0
                }
                .buttonStyle(.plain)
                .frame(width: 76, height: 36)
            }
            Text("A State.value write schedules one re-render.\n" +
                 "Mounted dui controls are patched in place.")
                .font(.caption)
                .foregroundColor(Color.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .background(Color.surface)
        .cornerRadius(24)
        .frame(width: 330)
    }
    .expand()
    .background(Color.background)
}

@main
struct CounterApp {
    var body: Scene {
        WindowGroup("SwimUI - Counter", width: 390, height: 500,
                    background: Color.background) {
            CounterView(counterModel)
        }
    }

    static func main() {
        setThemeVariant("light")
        launch(CounterApp().body)
    }
}
