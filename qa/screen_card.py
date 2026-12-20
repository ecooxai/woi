"""Full-screen card for screen tests: a number and colour that change, and a log
of where it was clicked and what was typed into its field. usage: screen_card.py LOG [seconds per card]"""
import os, random, subprocess, sys, time, tkinter as tk

log = open(sys.argv[1], "a", buffering=1)
every = int(float(sys.argv[2] if len(sys.argv) > 2 else 9) * 1000)
colours = {"red": "#c00000", "green": "#007a1f", "blue": "#0033cc", "orange": "#e07000", "purple": "#7a1fa0"}
note = lambda text: print(f"{time.time():.2f} {text}", file=log)
root = tk.Tk()
root.overrideredirect(True)
root.geometry(f"{root.winfo_screenwidth()}x{root.winfo_screenheight()}+0+0")
root.configure(cursor="left_ptr")
TEXT = int(os.environ.get("CARD_TEXT", 20))  # height of the labels' font in pixels


def label(text):
    # Tk may have only tiny bitmap fonts, so ffmpeg writes the text.
    size = f"{int(TEXT * 0.75 * len(text) + TEXT * 2)}x{TEXT * 2}"
    draw = f"drawtext=font='DejaVu Sans':text='{text}':fontsize={TEXT}:x=(w-tw)/2:y=(h-th)/2"
    png = subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", f"color=white:s={size}", "-vf", draw,
                          "-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "-"], stdout=subprocess.PIPE, check=True)
    image = tk.PhotoImage(data=png.stdout)
    widget = tk.Label(root, image=image, bd=0)
    widget.image = image
    return widget


# The digits are drawn as 3x5 blocks.
GLYPHS = "75557 26227 71747 71717 55711 74717 74757 71111 75757 75717".split()
number = tk.Canvas(root, width=480, height=200, highlightthickness=0)
number.place(relx=0.5, rely=0.3, anchor="center")
save = label("Save")
save.place(relx=0.5, rely=0.5, anchor="center")

delete = label("Delete")
delete.place(relx=0.8, rely=0.8, anchor="center")
label("Name").place(relx=0.1, rely=0.8, anchor="center")
name_field = tk.Entry(root, font=("DejaVu Sans", -28), bg="white", fg="black", width=16)
name_field.place(relx=0.26, rely=0.8, anchor="center")
name_field.bind("<Button-1>", lambda e: name_field.focus_force())  # there is no window manager
name_field.bind("<KeyRelease>", lambda e: note(f"typed {name_field.get()!r} {e.keysym}"))


def change():
    name = random.choice([c for c in colours if c != getattr(change, "name", "")])
    change.name, value = name, random.randint(100, 999)
    root.configure(bg=colours[name])
    number.configure(bg=colours[name])
    number.delete("all")
    for i, digit in enumerate(str(value)):
        for y, row in enumerate(GLYPHS[int(digit)]):
            for x in range(3):
                if int(row) >> (2 - x) & 1:
                    left, top = i * 160 + x * 40, y * 40
                    number.create_rectangle(left, top, left + 40, top + 40, fill="white", outline="")
    note(f"card {value} {name}")
    root.attributes("-topmost", True)
    root.lift()
    root.after(every, change)


names = {save: " on Save", delete: " on Delete", name_field: " on Name"}
root.bind_all("<Button-1>", lambda e: note(f"click {e.x_root},{e.y_root}{names.get(e.widget, '')}"))
change()
root.event_generate("<Motion>", warp=True, x=1000, y=300)
root.mainloop()
