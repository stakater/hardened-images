// Control: a program that does not compile must make javac exit non-zero.
public class Broken {
    public static void main(String[] args) {
        System.out.println("never compiled")
    }
}
