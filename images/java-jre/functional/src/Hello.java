import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.stream.LongStream;

// The functional test's program: its argument (how it was run), a record, a
// stream, the SHA-256 of "stakater" and the runtime's feature version, on
// one line.
public class Hello {
    record Sum(long n, long total) {}

    public static void main(String[] args) throws Exception {
        String how = args.length > 0 ? args[0] : "plain";
        Sum sum = new Sum(100, LongStream.rangeClosed(1, 100).sum());
        String sha = HexFormat.of().formatHex(
                MessageDigest.getInstance("SHA-256").digest("stakater".getBytes(StandardCharsets.UTF_8)));
        System.out.println("hello " + how + " sum=" + sum.total() + " sha256=" + sha
                + " java=" + Runtime.version().feature());
    }
}
