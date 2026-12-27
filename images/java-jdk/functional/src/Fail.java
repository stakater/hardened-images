// Control: a program that throws must make java exit non-zero.
public class Fail {
    public static void main(String[] args) {
        throw new IllegalStateException("functional-test-expected-failure");
    }
}
