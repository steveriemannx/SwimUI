// `as?` / `as!` / `is` on optional-typed sources must flatten the optional.
import Foundation

class Animal {
    var name: String = ""
    init(name: String) { self.name = name }
}

class Dog: Animal {
    var breed: String = ""
    init(name: String, breed: String) {
        self.breed = breed
        super.init(name: name)
    }
}

let dog = Dog(name: "Rex", breed: "lab")
let asAnimal: Animal = dog
let optionalAnimal: Animal? = dog
let nilAnimal: Animal? = nil

if let d = asAnimal as? Dog {
    print("direct:", d.name, d.breed)
}
if let d = optionalAnimal as? Dog {
    print("optional:", d.name, d.breed)
} else {
    print("optional: no")
}
if let d = nilAnimal as? Dog {
    print("nil:", d.name)
} else {
    print("nil: none")
}
print("is checks:", asAnimal is Dog, optionalAnimal is Dog, nilAnimal is Dog)

let forced = optionalAnimal as! Dog
print("forced:", forced.breed)

// Optional payload that is not a class instance (Int?).
let number: Int? = 42
if let n = number as? Int {
    print("int optional:", n)
}
