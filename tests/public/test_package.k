import kboot from "../..";
import kboot.prelude;

fn test_public_entry() {
    let settings = kboot::configure("example", "1.0.0");
    assert(settings.name[..] == "example");
    assert(settings.version[..] == "1.0.0");
    var response = ResponseSync { .. };
    assert(response.status == 200);
}
