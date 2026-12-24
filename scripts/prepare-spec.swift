// Makes Immich's OpenAPI spec digestible for swift-openapi-generator. Reads the spec from argv[1] and writes the
// adjusted copy to argv[2]. Run by scripts/regenerate.sh; the committed spec stays unchanged.
//
// 1. Drops `contentEncoding: base64url`. OpenAPIKit only accepts the RFC 2045 values and fails to parse the spec.
// 2. Rewrites properties of the form `anyOf: [X, {type: null}]` to a plain optional X. The generator skips the
//    null branch and then drops the whole property (asset.stack, face.person, ...), so without this those fields
//    would be missing from the generated types.
// 3. Changes `application/octet-stream` responses to `*/*`. Immich declares downloads and thumbnails as
//    octet-stream but sends the real type (image/jpeg, video/mp4, ...), which the generated client rejects.

import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: prepare-spec.swift <in.json> <out.json>\n".data(using: .utf8)!)
    exit(2)
}

let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
var spec = try JSONSerialization.jsonObject(with: data) as! [String: Any]

func isNull(_ value: Any) -> Bool {
    (value as? [String: Any])?["type"] as? String == "null"
}

var droppedEncodings = 0
var collapsedNullables = 0
var widenedResponses = 0

func clean(_ value: Any) -> Any {
    if var object = value as? [String: Any] {
        if object["contentEncoding"] as? String == "base64url" {
            object.removeValue(forKey: "contentEncoding")
            droppedEncodings += 1
        }
        if var properties = object["properties"] as? [String: Any] {
            var required = object["required"] as? [String] ?? []
            for (name, raw) in properties {
                guard let property = raw as? [String: Any],
                    let anyOf = property["anyOf"] as? [Any], anyOf.count == 2,
                    let nonNull = anyOf.first(where: { !isNull($0) }) as? [String: Any],
                    anyOf.contains(where: isNull)
                else { continue }
                // Keep the description for the doc comment (OpenAPI 3.1 allows it next to $ref).
                var replacement = nonNull
                if let description = property["description"] { replacement["description"] = description }
                properties[name] = replacement
                required.removeAll { $0 == name }
                collapsedNullables += 1
            }
            object["properties"] = properties
            if object["required"] != nil {
                object["required"] = required
            }
        }
        if var responses = object["responses"] as? [String: Any] {
            for (code, raw) in responses {
                guard var response = raw as? [String: Any],
                    var content = response["content"] as? [String: Any],
                    let binary = content.removeValue(forKey: "application/octet-stream")
                else { continue }
                content["*/*"] = binary
                response["content"] = content
                responses[code] = response
                widenedResponses += 1
            }
            object["responses"] = responses
        }
        for (key, child) in object {
            object[key] = clean(child)
        }
        return object
    }
    if let array = value as? [Any] {
        return array.map(clean)
    }
    return value
}

spec = clean(spec) as! [String: Any]
let out = try JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
try out.write(to: URL(fileURLWithPath: args[2]))
print("prepare-spec: dropped \(droppedEncodings) base64url encodings, made \(collapsedNullables) nullable refs optional, widened \(widenedResponses) binary responses")
