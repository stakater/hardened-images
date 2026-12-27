import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;

// GET a URL over https with the JDK's HTTP client and its default trust
// (javax.net.ssl.trustStore when set, else lib/security/cacerts). Prints the
// status and the body; on any failure prints the exception and exits 1.
public class TlsClient {
    public static void main(String[] args) {
        try {
            HttpClient client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(10)).build();
            HttpResponse<String> response = client.send(
                    HttpRequest.newBuilder(URI.create(args[0])).timeout(Duration.ofSeconds(10)).build(),
                    HttpResponse.BodyHandlers.ofString());
            System.out.println("status=" + response.statusCode() + " body=" + response.body());
        } catch (Exception e) {
            System.out.println("tls-client failed: " + e);
            System.exit(1);
        }
    }
}
