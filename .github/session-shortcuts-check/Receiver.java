// Temporary check, not part of the app. A Java window that stands in for the ScreenConnect client, which is a
// Java app too (OpenJDK 17, by the vendor's notes): it writes down every key event Java hands to it.
import java.awt.Canvas;
import java.awt.Color;
import java.awt.Desktop;
import java.awt.EventQueue;
import java.awt.Frame;
import java.awt.KeyboardFocusManager;
import java.awt.event.KeyAdapter;
import java.awt.event.KeyEvent;
import java.awt.event.WindowAdapter;
import java.awt.event.WindowEvent;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.StandardOpenOption;

public class Receiver {
    static Path log;

    static synchronized void note(String text) {
        String line = String.format("%.3f %s%n", System.nanoTime() / 1e9, text);
        try {
            Files.write(log, line.getBytes(StandardCharsets.UTF_8), StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        } catch (IOException e) {
            System.err.println("could not write the log: " + e);
        }
    }

    static String describe(KeyEvent e) {
        String kind = e.getID() == KeyEvent.KEY_PRESSED ? "pressed" : e.getID() == KeyEvent.KEY_RELEASED ? "released" : "typed";
        return kind + " code=" + e.getKeyCode() + " meta=" + e.isMetaDown() + " shift=" + e.isShiftDown()
            + " ctrl=" + e.isControlDown() + " alt=" + e.isAltDown();
    }

    static void comeForward(Frame frame, Canvas canvas) {
        try {
            Desktop.getDesktop().requestForeground(true);
        } catch (Throwable t) {
            note("state could not ask to come forward: " + t);
        }
        frame.toFront();
        canvas.requestFocusInWindow();
    }

    public static void main(String[] args) throws Exception {
        log = Paths.get(args[0]);
        // The check asks this window to come forward by creating this file.
        Path forward = Paths.get(args[0] + ".forward");
        EventQueue.invokeLater(() -> {
            Frame frame = new Frame("ScreenConnect - RUNNER - Connected");
            Canvas canvas = new Canvas();
            canvas.setBackground(Color.DARK_GRAY);
            canvas.setFocusable(true);
            // What a remote-control client has to do, or Tab would move the focus here and never reach the remote.
            canvas.setFocusTraversalKeysEnabled(false);
            frame.setFocusTraversalKeysEnabled(false);
            frame.add(canvas);
            frame.setBounds(60, 80, 800, 560);
            // Everything Java is given, before anything can use it up; then what the component itself gets.
            KeyboardFocusManager.getCurrentKeyboardFocusManager().addKeyEventDispatcher(e -> {
                note("dispatcher " + describe(e));
                return false;
            });
            canvas.addKeyListener(new KeyAdapter() {
                @Override public void keyPressed(KeyEvent e) { note("listener " + describe(e)); }
                @Override public void keyReleased(KeyEvent e) { note("listener " + describe(e)); }
            });
            frame.addWindowFocusListener(new WindowAdapter() {
                @Override public void windowGainedFocus(WindowEvent e) { note("state window has the keyboard"); }
                @Override public void windowLostFocus(WindowEvent e) { note("state window lost the keyboard"); }
            });
            frame.addWindowListener(new WindowAdapter() {
                @Override public void windowClosing(WindowEvent e) { note("state closing"); System.exit(0); }
            });
            frame.setVisible(true);
            comeForward(frame, canvas);
            new javax.swing.Timer(150, tick -> {
                if (Files.exists(forward)) {
                    try { Files.delete(forward); } catch (IOException ignored) { }
                    comeForward(frame, canvas);
                }
            }).start();
            note("ready pid=" + ProcessHandle.current().pid() + " java=" + System.getProperty("java.version")
                + " vendor=" + System.getProperty("java.vendor"));
        });
    }
}
