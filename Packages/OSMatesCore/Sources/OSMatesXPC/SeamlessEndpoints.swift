import Foundation
import OSMatesApplication
import XPC

// A worker's endpoint for a window host travels as a reply's attachment, as an XPC endpoint object (ADR-0249 point 13).
extension SeamlessEndpoint {
    public var xpcEndpoint: XPCEndpoint? {
        value as? XPCEndpoint
    }
}

extension MessageEnvelope {
    private static let endpointKey = "endpoint"

    static func attachment(for endpoint: SeamlessEndpoint) throws -> xpc_object_t {
        guard let xpcEndpoint = endpoint.xpcEndpoint else {
            throw XPCTransportError.malformedMessage("the worker's endpoint is not an XPC endpoint")
        }
        var dictionary = XPCDictionary()
        dictionary[endpointKey] = xpcEndpoint
        guard let object: xpc_object_t = dictionary[endpointKey] else {
            throw XPCTransportError.malformedMessage("the worker's endpoint cannot be handed over")
        }
        return object
    }

    static func endpoint(from attachment: xpc_object_t?) throws -> SeamlessEndpoint {
        guard let attachment, xpc_get_type(attachment) == XPC_TYPE_ENDPOINT else {
            throw XPCTransportError.malformedMessage("the reply carries no endpoint")
        }
        return SeamlessEndpoint(XPCEndpoint(attachment))
    }
}
