import OSMatesApplication
import OSMatesDomain

#if OSMATES_OFFICIAL_EDITION
    import OSMatesPro
#endif

// The official app's account source, which only a build with the private package has; osmatesd takes it on any
// version and channel, and a build without it runs everything before 1.0.0 and Free from it (ADR-0164 point 6).
public enum OfficialEdition {
    public static func source(for build: EditionBuild) -> (any EditionSource)? {
        #if OSMATES_OFFICIAL_EDITION
            OSMatesPro.editionSource(for: build)
        #else
            nil
        #endif
    }
}
