import os
import json
import numpy as np
from PIL import Image, ImageDraw, ImageFilter
from collections import deque

src_path = "/Users/richardholguin/.gemini/antigravity/scratch/musa-walker/assets/musa_crop.png"
out_dir = "/Users/richardholguin/.gemini/antigravity/scratch/musa-walker/assets/parts"
os.makedirs(out_dir, exist_ok=True)

im = Image.open(src_path).convert("RGBA")
arr = np.array(im)
H, W, _ = arr.shape

# Trim edges with wallpaper bleed & top rounded corners
arr[:, :8, :] = [0, 0, 0, 255]
arr[:45, :60, :] = [0, 0, 0, 255]
arr[:45, W-60:, :] = [0, 0, 0, 255]

# Remove bottom call-control pill completely
for y in range(815, H):
    for x in range(180, 395):
        r, g, b = int(arr[y, x, 0]), int(arr[y, x, 1]), int(arr[y, x, 2])
        is_pill_grey = (max(r,g,b) - min(r,g,b) < 28) and (r > 65) and (r < 215)
        is_pill_red = (r > 120 and g < 85 and b < 85)
        is_pill_dark = (r < 75 and g < 75 and b < 75)
        in_pill = (y >= 818 and 188 <= x <= 382) or (y >= 826 and 182 <= x <= 388)
        if in_pill and (is_pill_grey or is_pill_red or is_pill_dark):
            arr[y, x] = [0, 0, 0, 255]
# Wipe anything below y=840 in the middle gap between shoes
arr[838:, 225:345, :] = [0, 0, 0, 255]

# Flood-fill exterior black background from edges
rgb = arr[:, :, :3].astype(np.int32)
luma = (rgb[:, :, 0] * 299 + rgb[:, :, 1] * 587 + rgb[:, :, 2] * 114) // 1000

bg = np.zeros((H, W), dtype=bool)
q = deque()
for x in range(W):
    for y in [0, H-1]:
        if luma[y, x] < 24:
            bg[y, x] = True
            q.append((y, x))
for y in range(H):
    for x in [0, W-1]:
        if luma[y, x] < 24 and not bg[y, x]:
            bg[y, x] = True
            q.append((y, x))

while q:
    cy, cx = q.popleft()
    for dy, dx in ((-1,0),(1,0),(0,-1),(0,1)):
        ny, nx = cy + dy, cx + dx
        if 0 <= ny < H and 0 <= nx < W and not bg[ny, nx]:
            if luma[ny, nx] < 22:
                bg[ny, nx] = True
                q.append((ny, nx))

# Keep ONLY the largest connected foreground component (removes any stray specks)
fg = ~bg
visited = np.zeros((H, W), dtype=bool)
best_comp = []
for y in range(H):
    for x in range(W):
        if fg[y, x] and not visited[y, x]:
            comp = []
            cq = deque([(y, x)])
            visited[y, x] = True
            while cq:
                cy, cx = cq.popleft()
                comp.append((cy, cx))
                for dy, dx in ((-1,0),(1,0),(0,-1),(0,1)):
                    ny, nx = cy + dy, cx + dx
                    if 0 <= ny < H and 0 <= nx < W and fg[ny, nx] and not visited[ny, nx]:
                        visited[ny, nx] = True
                        cq.append((ny, nx))
            if len(comp) > len(best_comp):
                best_comp = comp

clean_fg = np.zeros((H, W), dtype=bool)
for cy, cx in best_comp:
    clean_fg[cy, cx] = True

# Smooth alpha edge
alpha = np.where(clean_fg, 255, 0).astype(np.uint8)
alpha_blur = np.array(Image.fromarray(alpha).filter(ImageFilter.GaussianBlur(radius=0.9)))
alpha_final = np.where(~clean_fg, 0, np.clip((alpha_blur.astype(np.float32) - 35) * (255.0 / 185.0), 0, 255)).astype(np.uint8)
arr[:, :, 3] = alpha_final

full_im = Image.fromarray(arr)
full_im.save(os.path.join(out_dir, "musa_full.png"))

# Create a clean-mouth copy of arr for the head part (replace static mouth with smooth cream face fill)
head_arr = arr.copy()
# Sample clean cream skin from cheek/chin area just below mouth (y=346..356, x=265..300)
skin_sample = np.median(arr[346:358, 265:302, :3].reshape(-1, 3), axis=0).astype(np.float32)
for y in range(310, 352):
    for x in range(248, 320):
        # Elliptical mask around mouth center (283, 330), rx=34, ry=18 with soft feather
        dx = (x - 283) / 34.0
        dy = (y - 330) / 18.0
        d = dx*dx + dy*dy
        if d < 1.0:
            blend = np.clip((1.0 - d) * 2.2, 0.0, 1.0)
            head_arr[y, x, :3] = (blend * skin_sample + (1 - blend) * head_arr[y, x, :3]).astype(np.uint8)

def make_poly_mask(polys, feather=4.0):
    m = Image.new("L", (W, H), 0)
    d = ImageDraw.Draw(m)
    for p in polys:
        d.polygon(p, fill=255)
    if feather > 0:
        m = m.filter(ImageFilter.GaussianBlur(radius=feather))
    return np.array(m, dtype=np.float32) / 255.0

def save_part(src_arr, mask, name):
    out = src_arr.copy()
    out[:, :, 3] = (out[:, :, 3].astype(np.float32) * mask).astype(np.uint8)
    Image.fromarray(out).save(os.path.join(out_dir, f"{name}.png"))

# 1. Head + beanie + furry beard/chin (generous overlap with neck/collar)
# Collar line curves from (125, 385) down through (278, 438) up to (435, 385)
head_mask = make_poly_mask([
    [(80, 20), (475, 20), (475, 390), (415, 425), (345, 442), (278, 445), (210, 442), (135, 418), (80, 385)]
], feather=4.0)
save_part(head_arr, head_mask, "part_head")

# 2. Left arm (viewer's left, with ring) - follows sleeve inner seam
arm_l_mask = make_poly_mask([
    [(0, 370), (140, 385), (138, 465), (124, 540), (118, 675), (0, 675)]
], feather=3.5)
save_part(arr, arm_l_mask, "part_arm_left")

# 3. Right arm (viewer's right, with watch) - follows sleeve inner seam
arm_r_mask = make_poly_mask([
    [(395, 385), (534, 370), (534, 675), (416, 675), (412, 540), (398, 465)]
], feather=3.5)
save_part(arr, arm_r_mask, "part_arm_right")

# 4. Left leg + sneaker (viewer's left)
leg_l_mask = make_poly_mask([
    [(80, 650), (269, 650), (269, 866), (80, 866)]
], feather=3.0)
save_part(arr, leg_l_mask, "part_leg_left")

# 5. Right leg + sneaker (viewer's right)
leg_r_mask = make_poly_mask([
    [(269, 650), (460, 650), (460, 866), (269, 866)]
], feather=3.0)
save_part(arr, leg_r_mask, "part_leg_right")

# 6. Torso (flannel + Pie Bird tee + upper jeans waist, excluding outer arms & lower legs)
torso_mask = make_poly_mask([
    [(112, 375), (425, 375), (425, 465), (414, 545), (420, 675), (390, 700), (145, 700), (115, 675), (122, 545), (112, 465)]
], feather=4.0)
save_part(arr, torso_mask, "part_torso")

# Verify exact composite looks seamless
comp = Image.new("RGBA", (W, H), (30, 34, 42, 255))
for name in ["part_leg_left", "part_leg_right", "part_arm_left", "part_arm_right", "part_torso", "part_head"]:
    p = Image.open(os.path.join(out_dir, f"{name}.png"))
    comp = Image.alpha_composite(comp, p)
comp.save(os.path.join(out_dir, "rig_preview.png"))
print("Extracted all 6 parts + rig_preview.png successfully!")
