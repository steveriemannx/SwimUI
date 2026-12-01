var scores: [String: Int] = [:]
scores["a"] = 1
scores["b"] = 2
scores["c"] = 3
print(scores.count)
print(scores["b"] ?? -1)

let removed = scores.removeValue(forKey: "b")
print(removed ?? -1)
print(scores.count)
print(scores.keys.sorted())

scores["b"] = 20
print(scores.count, scores["b"] ?? -1)

scores["a"] = 10
print(scores.count, scores["a"] ?? -1)

print(scores.removeValue(forKey: "missing") ?? -1)
print(scores.count)

for (key, value) in scores {
    print(key, value)
}
