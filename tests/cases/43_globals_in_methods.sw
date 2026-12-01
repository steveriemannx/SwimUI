// Module globals referenced from inside methods/extension methods, and the
// precedence between extension members, instance members and globals.
let greeting = "hello"
var counter = 0
let extra = "global-extra"

func twice(_ value: Int) -> Int { return value * 2 }
let plusOne = { (value: Int) -> Int in return value + 1 }

class Greeter {
    var name: String = ""
    func describe() -> String {
        counter += 1
        return greeting + " " + name + " " + String(twice(3)) + " " +
            String(plusOne(4)) + " " + extra()
    }
}

extension Greeter {
    func extra() -> String { return "member-extra" }
    func shout() -> String { return describe().uppercased() }
    func greet() -> String { return "hi from " + name }
}

let greeter = Greeter()
greeter.name = "swim"
print(greeter.describe())
print(greeter.shout())
print(greeter.greet())
print(counter, greeting, extra)
