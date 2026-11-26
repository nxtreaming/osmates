import OSMatesApplication
import OSMatesDomain

#if OSMATES_OFFICIAL_EDITION
    import OSMatesPro
#endif

// The official account, which only a build with the private package has (ADR-0164 point 6).
public enum OfficialEdition {
    public static func account(_ context: AccountContext) -> (any OfficialAccount)? {
        #if OSMATES_OFFICIAL_EDITION
            OSMatesPro.account(context)
        #else
            nil
        #endif
    }
}
