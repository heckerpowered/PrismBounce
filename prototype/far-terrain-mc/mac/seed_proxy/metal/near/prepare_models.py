"""Pack the Java resource templates for Metal; no reference occupancy or per-world geometry is read."""
import sys
from pathlib import Path
import numpy as np
d=Path(sys.argv[1])
m=np.fromfile(d/'models.be','>u4').astype('<u4').reshape(-1,25)
assert np.all(m[:,0]==np.sort(m[:,0])) and 1<=m[:,0].min() and m[:,0].max()<=10
m.tofile(d/'models.bin')
np.searchsorted(m[:,0],np.arange(12)).astype('<u4').tofile(d/'ranges.bin')
