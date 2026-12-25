with open("first.bin", "wb") as f:
    f.write(bytes([0, 42, 255]))
name = input("Name? ")
with open("greeting.txt", "w") as f:
    f.write("Hello, " + name)
print("Saved")
