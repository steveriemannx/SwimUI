// Enum case shorthand inside a default argument, a method argument and a
// comparison: the case must be built with the declared enum type, not guessed
// among the enums that share the case name.
//
// Regression: default-argument values and method-call arguments were emitted
// as untyped enum cases; `.south`/`.horizontal` then belonged to whichever
// enum was registered first, so the call could not bind and the failure showed
// up in the next chained call ("cannot call ... on nil").

enum Direction {
    case north
    case south
}

enum Axis {
    case horizontal
    case vertical
}

enum Alignment {
    case leading
    case center
}

class Compass {
    var axis = Axis.horizontal
    var alignment = Alignment.center

    func turn(_ direction: Direction) -> String {
        if direction == .south {
            return "south"
        }
        return "north"
    }

    func describe(dir: Direction = .south) -> String {
        if dir == .north {
            return "north"
        }
        return "south"
    }
}

func directionName(_ direction: Direction = .south) -> String {
    switch direction {
    case .north: return "N"
    case .south: return "S"
    }
}

func alignmentName(_ alignment: Alignment = .center) -> String {
    if alignment == .leading {
        return "leading"
    }
    return "center"
}

let compass = Compass()
print(directionName())
print(directionName(.north))
print(compass.turn(.south))
print(compass.describe())
print(compass.describe(dir: .north))
print(alignmentName())
print(alignmentName(.leading))
if compass.axis == .horizontal {
    print("axis horizontal")
}
if compass.alignment == .center {
    print("alignment center")
}
