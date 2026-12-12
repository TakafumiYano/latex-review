#!/usr/bin/env python3
"""Generate original, reproducible synthetic figures for the Japanese review.

Dependencies: numpy, matplotlib. No downloaded images or external datasets.
Run from the repository with the bundled Python and test-output/image-python
on PYTHONPATH. Use --pages 24 to regenerate selected pages.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.colors import ListedColormap
from matplotlib.patches import Circle, FancyArrowPatch, FancyBboxPatch, Rectangle
import numpy as np

ROOT = Path(__file__).resolve().parent
OUT = ROOT / "images"
TEAL, ORANGE, BLUE = "#287d8e", "#d98645", "#4e70aa"
INK, GRAY, LIGHT = "#263d48", "#7e8d94", "#e9eff1"
plt.rcParams.update({
    "font.family": "DejaVu Sans", "font.size": 12,
    "axes.titlesize": 13, "axes.labelsize": 12, "xtick.labelsize": 12,
    "ytick.labelsize": 12, "legend.fontsize": 12, "figure.titlesize": 14,
    "axes.spines.top": False, "axes.spines.right": False,
    "axes.labelcolor": INK, "text.color": INK, "xtick.color": INK,
    "ytick.color": INK, "axes.edgecolor": "#b2bec4",
    "grid.color": LIGHT, "grid.linewidth": 0.8, "lines.linewidth": 2,
    "savefig.facecolor": "white", "figure.facecolor": "white",
    "axes.prop_cycle": plt.cycler(color=[TEAL, ORANGE, BLUE, GRAY]),
})


def canvas(title, panels=1, *, diagram=False):
    fig, axes = plt.subplots(1, panels, figsize=(8, 3.6), squeeze=False)
    axes = list(axes.ravel())
    fig.subplots_adjust(left=.105 if panels < 3 else .035, right=.975,
                        bottom=.21 if not diagram else .09, top=.79,
                        wspace=.37 if panels == 2 else .24)
    fig.suptitle(title, y=.97, fontweight="bold")
    if diagram:
        for ax in axes: ax.axis("off")
    else:
        for ax in axes: ax.grid(alpha=.65, zorder=0)
    return fig, axes


def finish(fig, page, nature="Synthetic example"):
    fig.text(.98, .025, nature, ha="right", fontsize=12, color=GRAY)
    path = OUT / f"p{page:02d}.png"
    fig.savefig(path, dpi=220)
    plt.close(fig)


def note(title, generation, reading, limits, **extra):
    return dict(title=title, generation=generation, reading=reading, limits=limits, **extra)


def box(ax, x, y, w, h, text, color=TEAL, fontsize=12):
    ax.add_patch(FancyBboxPatch((x, y), w, h, boxstyle="round,pad=0.015,rounding_size=0.025",
                               linewidth=1.3, edgecolor=color, facecolor=color + "10"))
    ax.text(x+w/2, y+h/2, text, ha="center", va="center", fontsize=fontsize, color=INK)


def arrow(ax, start, end, color=GRAY, style="-", curved=0):
    ax.add_patch(FancyArrowPatch(start, end, arrowstyle="-|>", mutation_scale=13,
                                linewidth=1.5, color=color, linestyle=style,
                                connectionstyle=f"arc3,rad={curved}"))


def phantom(n=128):
    grid = np.linspace(-1, 1, n)
    x, y = np.meshgrid(grid, grid)
    disks = [(0., 0., .82, .28), (-.25, .21, .19, .58), (.24, -.23, .26, .42)]
    image = np.zeros((n, n))
    for cx, cy, r, density in disks:
        image += density * ((x-cx)**2 + (y-cy)**2 <= r*r)
    return grid, image, disks


def p03():
    fig, (ax,) = canvas("From an unknown object to measured data", diagram=True)
    ax.set(xlim=(0, 1), ylim=(0, 1))
    box(ax, .02, .43, .24, .30, "Unknown state\n$x$")
    box(ax, .38, .43, .24, .30, "Forward model\n$F$", BLUE)
    box(ax, .74, .43, .24, .30, "Measurements\n$y$", ORANGE)
    arrow(ax, (.27, .58), (.37, .58)); arrow(ax, (.63, .58), (.73, .58))
    ax.text(.50, .87, r"$y = F(x) + \varepsilon$", ha="center", fontsize=17)
    arrow(ax, (.86, .33), (.14, .33), TEAL, style="--", curved=-.10)
    ax.text(.5, .07, "Inverse inference: data + assumptions", ha="center", fontsize=13)
    finish(fig, 3, "Conceptual diagram")
    return note("順問題と逆推論", "xからFを介してyが生じる関係を自作した概念図。", "右向きが測定の生成過程、破線が逆推論。", "逆向き矢印は逆写像の存在・一意性・安定性を意味しない。")


def p04():
    fig, (a, b) = canvas("Different states can produce exactly the same data", 2)
    x = np.linspace(0, 1, 100)
    a.plot(x, 1-x, color=GRAY, label=r"$x_1+x_2=1$")
    a.scatter([.2, .8], [.8, .2], c=[TEAL, ORANGE], s=75, zorder=3)
    a.annotate("State A", (.2,.8), xytext=(.27,.88), fontsize=12)
    a.annotate("State B", (.8,.2), xytext=(.49,.09), fontsize=12)
    a.set(xlabel=r"$x_1$", ylabel=r"$x_2$", xlim=(0,1), ylim=(0,1), title="A family of valid states")
    b.bar([0, 1], [1, 1], color=[TEAL, ORANGE], width=.5)
    b.set(xticks=[0,1], xticklabels=["State A", "State B"], ylim=(0,1.35), ylabel=r"Measurement $y$", title=r"$A=[1\quad1]$")
    b.text(.5, 1.13, "Identical measurements", ha="center", fontsize=12)
    finish(fig, 4, "Exact linear example")
    return note("非同定性", "A=[1,1]、xA=(0.2,0.8)、xB=(0.8,0.2)を直接計算し両者のy=1を描画。", "直線上の全状態は同じ測定値を与える。", "非負な2変数1観測の例であり、全逆問題が非一意という主張ではない。")


def p05():
    fig, (a, b) = canvas("Small singular values amplify measurement error", 2)
    sigma = np.array([1, .25, .06, .015, .003])
    error = .002 * np.ones(5)
    index = np.arange(1,6)
    a.semilogy(index, sigma, "o-", color=TEAL)
    a.set(xlabel="Singular direction", ylabel=r"Singular value $\sigma_i$", xticks=index, title="Diagonal forward operator")
    b.semilogy(index, error/sigma, "o-", color=ORANGE, label="Direct inverse")
    b.semilogy(index, sigma*error/(sigma*sigma+.001), "s-", color=BLUE, label="Regularized")
    b.set(xlabel="Singular direction", ylabel="Error magnitude", xticks=index, title=r"Equal data errors: $0.002$")
    b.legend(loc="upper left", frameon=False, fontsize=12)
    finish(fig, 5)
    return note("特異値と誤差増幅", "対角Aの特異値[1,.25,.06,.015,.003]に各成分0.002の測定誤差を加えた。直接逆とσ/(σ²+0.001)のフィルタを計算。", "小さい特異値方向ほど直接逆の誤差が増える。", "正則化線は誤差伝播成分のみで、真値に対するバイアスを含む総誤差ではない。")


def p06():
    fig, (a, b) = canvas("A noise model changes how residuals are treated", 2)
    rng = np.random.default_rng(600)
    clean = rng.normal(0,.5,2500)
    outliers = clean.copy(); indices = rng.choice(len(clean),250,replace=False); outliers[indices] += rng.normal(0,3,250)
    bins = np.linspace(-4,4,45)
    a.hist(clean,bins=bins,density=True,histtype="step",linewidth=2,color=TEAL,label="Gaussian")
    a.hist(outliers,bins=bins,density=True,histtype="step",linewidth=2,color=ORANGE,label="Contaminated")
    a.set(xlabel="Measurement error",ylabel="Density",title="Drawn noise samples")
    a.legend(frameon=False,fontsize=12)
    r = np.linspace(-3,3,300)
    b.plot(r,.5*r*r,label="Squared loss")
    b.plot(r,np.where(abs(r)<=1,.5*r*r,abs(r)-.5),label="Huber loss")
    b.set(xlabel="Residual",ylabel="Loss",title=r"Huber threshold $\delta=1$")
    b.legend(frameon=False,fontsize=12)
    finish(fig, 6)
    return note("雑音分布と損失関数", "seed600、2500個のN(0,.5²)とその10%にN(0,3²)を加えた標本。右は二乗損失と閾値1のHuber損失。", "裾の厚い誤差では大残差の扱いが変わる。", "ヒストグラムは[-4,4]の表示範囲で正規化されている。推定器の優劣・外れ値除去精度を比較していない。")


def p07():
    fig,(a,b)=canvas("Least squares fits data under a specified model",2)
    rng=np.random.default_rng(700); x=np.linspace(-1,1,28); truth=.7+1.2*x; y=truth+rng.normal(0,.23,len(x))
    design=np.column_stack([np.ones_like(x),x]); beta=np.linalg.lstsq(design,y,rcond=None)[0]; fit=design@beta
    a.scatter(x,y,s=22,color=GRAY,alpha=.75,label="Observed")
    a.plot(x,fit,color=TEAL,label="OLS fit"); a.plot(x,truth,"--",color=ORANGE,label="True mean")
    a.set(xlabel="Input",ylabel="Response",title="Linear model")
    a.legend(frameon=False,fontsize=12)
    b.axhline(0,color=GRAY,lw=1); b.scatter(x,y-fit,s=28,color=TEAL)
    b.set(xlabel="Input",ylabel="Residual",title="Residuals after fitting")
    finish(fig,7)
    return note("最小二乗", "seed700、y=.7+1.2x+N(0,.23²)、28点。numpy.linalg.lstsqで切片と傾きを計算。", "フィット線と残差を併記し、データへの適合を確認する。", "残差が小さいことはモデルの物理的正しさ・因果性を保証しない。", fitted_intercept=float(beta[0]),fitted_slope=float(beta[1]))


def p08():
    fig,(a,b)=canvas("Regularization trades unstable detail for smoothing",2)
    n=70; x=np.linspace(0,1,n); truth=np.exp(-((x-.28)/.07)**2)+.7*np.exp(-((x-.68)/.10)**2)
    A=np.exp(-.5*((x[:,None]-x[None,:])/.045)**2); A/=A.sum(axis=1,keepdims=True)
    rng=np.random.default_rng(800); measured=A@truth+rng.normal(0,.015,n)
    a.plot(x,truth,"--",color=GRAY,label="True signal"); a.plot(x,measured,color=TEAL,label="Blurred + noise")
    a.set(xlabel="Position",ylabel="Amplitude",title="Forward blur"); a.legend(frameon=False,fontsize=12)
    b.plot(x,truth,"--",color=GRAY,lw=1.5,label="True")
    for lam,color in zip([.0001,.01,.2],[ORANGE,TEAL,BLUE]):
        estimate=np.linalg.solve(A.T@A+lam*np.eye(n),A.T@measured)
        b.plot(x,estimate,color=color,lw=1.6,label=f"$\\lambda={lam:g}$")
    b.set(xlabel="Position",ylabel="Estimate",ylim=(-.4,1.7),title=r"$\|Ax-y\|^2+\lambda\|x\|^2$")
    b.legend(frameon=False,fontsize=12,ncol=2,loc="upper right")
    finish(fig,8)
    return note("Tikhonov正則化", "70点の2峰信号をGaussian行正規化行列でぼかしseed800の標準偏差.015雑音を付与。(AᵀA+λI)⁻¹Aᵀyをλ=.0001,.01,.2で計算。", "小λの変動と大λの抑制・バイアスが変わる。", "この1標本で最適λを推奨していない。正則化は同定性の欠如そのものを測定情報なしに解消しない。")


def p09():
    fig,(a,b)=canvas("Sparse and dense states encode different assumptions",2)
    n=32; index=np.arange(n); sparse=np.zeros(n); sparse[[4,11,19,26]]=[.8,-.6,1,-.4]
    dense=np.sin(index*.45)+.35*np.cos(index*.21); dense*=np.linalg.norm(sparse)/np.linalg.norm(dense)
    for ax,values,color,title in [(a,sparse,TEAL,"Sparse: 4 active coefficients"),(b,dense,ORANGE,"Dense: many small coefficients")]:
        markers,stems,baseline=ax.stem(index,values); markers.set_color(color);markers.set_markersize(3);stems.set_color(color);baseline.set_color(GRAY)
        ax.set(xlabel="Coefficient index",ylabel="Value",ylim=(-1.05,1.15),title=title)
    finish(fig,9)
    return note("疎性と表現", "32成分のうち4成分だけ非ゼロのベクトルと、sin/cosを組み合わせた密ベクトルを生成。両者のL2ノルムを一致。", "疎性は大きさだけでなく係数の分布・表現に関する仮定。", "疎性による回復の保証や実データでの正しさを示していない。")


def p10():
    fig,(a,b)=canvas("Total variation can preserve steps in a noisy signal",2)
    n=120;x=np.linspace(0,1,n);truth=np.where(x<.3,.2,np.where(x<.7,1,.5));rng=np.random.default_rng(1000);y=truth+rng.normal(0,.16,n)
    D=np.diff(np.eye(n),axis=0);rho=1.;lam=.30;solve=np.linalg.inv(np.eye(n)+rho*D.T@D)
    estimate=y.copy();z=D@estimate;u=np.zeros(n-1);iterations=500
    for _ in range(iterations):
        estimate=solve@(y+rho*D.T@(z-u)); v=D@estimate+u
        z=np.sign(v)*np.maximum(abs(v)-lam/rho,0);u+=D@estimate-z
    a.plot(x,y,color=GRAY,lw=1,alpha=.8,label="Observed");a.plot(x,truth,color=ORANGE,label="True step")
    b.plot(x,y,color=GRAY,lw=.8,alpha=.35);b.plot(x,truth,"--",color=ORANGE,label="True step");b.plot(x,estimate,color=TEAL,label="TV estimate")
    for ax,title in [(a,"Input data"),(b,r"$\frac{1}{2}\|x-y\|^2+0.30\|Dx\|_1$")]:
        ax.set(xlabel="Position",ylabel="Amplitude",ylim=(-.25,1.55),title=title);ax.legend(frameon=False,fontsize=12)
    finish(fig,10)
    return note("1次元TV正則化", "seed1000、120点3段階信号に標準偏差.16雑音を加え、差分Dを用いた0.5||x-y||²+.30||Dx||₁をADMM(ρ=1、500反復)で計算。", "L1差分罰則の区分的に一定な推定の特徴を可視化。", "TVは細部の消失や階段状アーチファクトも生じうる。単一合成例で汎用性能を比較していない。", primal_residual=float(np.linalg.norm(D@estimate-z)),iterations=iterations)


def p11():
    fig,(ax,)=canvas("Gaussian prior and likelihood define a Gaussian posterior")
    x=np.linspace(-3,3,500);norm=lambda mu,sd:np.exp(-.5*((x-mu)/sd)**2)/(sd*np.sqrt(2*np.pi))
    mu=1.2/(1+.4**2);sd=np.sqrt(1/(1+1/.4**2))
    ax.plot(x,norm(0,1),color=GRAY,label="Prior")
    ax.plot(x,norm(1.2,.4),color=ORANGE,label="Normalized likelihood")
    ax.plot(x,norm(mu,sd),color=TEAL,label="Posterior")
    ax.set(xlabel="Unknown scalar",ylabel="Density",xlim=(-3,3))
    ax.legend(frameon=False,loc="upper left",ncol=1)
    finish(fig,11,"Exact Gaussian calculation")
    return note("正規分布のベイズ更新", "事前N(0,1)、観測y=1.2、尤度N(x,.4²)。事後平均1.2/(1+.4²)、分散1/(1+1/.4²)を解析計算。", "事前と測定精度の両方が事後分布を決める。", "尤度曲線はx上で正規化して比較している。仮定したモデルが正しいことの検証ではない。",posterior_mean=mu,posterior_sd=float(sd))


def p12():
    fig,(ax,)=canvas("Credible bands depend on the assumed statistical model")
    rng=np.random.default_rng(1200);x=np.linspace(0,1,9);y=.3+1.4*x+rng.normal(0,.25,len(x));X=np.column_stack([np.ones_like(x),x])
    cov=np.linalg.inv(X.T@X/.25**2+np.eye(2)/4);beta=cov@X.T@y/.25**2
    xx=np.linspace(-.6,1.6,240);XX=np.column_stack([np.ones_like(xx),xx]);mean=XX@beta;variance=np.einsum("ij,jk,ik->i",XX,cov,XX)
    ax.fill_between(xx,mean-1.96*np.sqrt(variance+.25**2),mean+1.96*np.sqrt(variance+.25**2),color=BLUE,alpha=.12,label="New-observation interval")
    ax.fill_between(xx,mean-1.96*np.sqrt(variance),mean+1.96*np.sqrt(variance),color=TEAL,alpha=.25,label="Mean-function interval")
    ax.plot(xx,mean,color=TEAL,label="Posterior mean");ax.scatter(x,y,color=ORANGE,s=28,zorder=4)
    ax.axvline(0,color=GRAY,lw=1,ls=":");ax.axvline(1,color=GRAY,lw=1,ls=":")
    ax.set(xlabel="Input (observations lie between 0 and 1)",ylabel="Response")
    ax.legend(frameon=False,fontsize=12,loc="upper left")
    finish(fig,12,"Synthetic data; pointwise 95% intervals")
    return note("条件付き不確実性", "seed1200の9観測、線形回帰、既知雑音σ=.25、係数の事前N(0,4I)。事後共分散を解析計算し平均関数と新観測の点ごと95%区間を描画。", "予測区間は平均関数の信用区間より広く、観測域外は傾きの不確実性が増す。", "同時被覆帯ではない。線形性・事前・既知雑音に条件づけられ、モデル誤指定の不確実性は含まない。")


def p13():
    fig,(ax,)=canvas("Optimization can settle at different local minima")
    f=lambda x:(x*x-1)**2+.25*x;g=lambda x:4*x*(x*x-1)+.25
    x=np.linspace(-1.65,1.65,600);ax.plot(x,f(x),color=GRAY,label="Objective")
    endpoints=[]
    for start,color,label in [(-1.45,TEAL,"Left initialization"),(1.45,ORANGE,"Right initialization")]:
        path=[start]
        for _ in range(200): path.append(path[-1]-.025*g(path[-1]))
        endpoint=path[-1];endpoints.append(endpoint)
        ax.plot(path[:18],f(np.array(path[:18])),"o",ms=3,color=color,alpha=.6)
        ax.scatter([endpoint],[f(endpoint)],s=75,color=color,zorder=4,label=label)
    ax.set(xlabel="Scalar parameter",ylabel="Objective value",ylim=(-.5,3),xlim=(-1.65,1.65))
    ax.legend(frameon=False,loc="upper center",fontsize=12)
    finish(fig,13,"Actual gradient-descent trajectories")
    return note("非凸最適化", "f(x)=(x²−1)²+.25x、初期値±1.45、ステップ幅.025で200回の勾配降下を実行。", "初期値により異なる局所極小へ到達する小例。", "学習済みモデルの損失面や実問題の収束挙動を再現したものではない。",final_parameters=endpoints)


def p14():
    fig,(a,b)=canvas("Measurement directions change linear-system conditioning",2,diagram=True)
    values=[]
    for ax,angles,title in [(a,np.deg2rad([-10,10]),"Nearly aligned"),(b,np.deg2rad([0,90]),"Orthogonal")]:
        ax.set(xlim=(-1.25,1.25),ylim=(-1.05,1.25),aspect="equal")
        ax.add_patch(Circle((0,0),1,fill=False,edgecolor=LIGHT,lw=2))
        A=np.column_stack([np.cos(angles),np.sin(angles)]);condition=np.linalg.cond(A);values.append(float(condition))
        for row,color in zip(A,[TEAL,ORANGE]):arrow(ax,(0,0),tuple(row),color)
        ax.scatter([0],[0],c=INK,s=20);ax.text(0,-.27,"unknown 2D vector",ha="center",fontsize=12)
        ax.set_title(title,fontsize=13);ax.text(0,-.98,f"cond(A) = {condition:.2f}",ha="center",fontsize=13)
    finish(fig,14,"Two unit-norm linear measurements")
    return note("センサ配置と条件数", "2次元ベクトルの射影測定を想定し、測定方向±10度と0/90度の2×2行列の2ノルム条件数を計算。", "独立した情報を得る方向の設計が条件数に影響する。", "現実のセンサ性能・空間的制約・雑音共分散・非線形性を無視した幾何学例。",condition_numbers=values)


def p15():
    fig,(a,b)=canvas("CT: line integrals of a simple disk phantom",2)
    grid,image,disks=phantom();angles=np.linspace(0,np.pi,120,endpoint=False);offset=np.linspace(-1,1,128)
    sinogram=np.zeros((len(offset),len(angles)))
    for cx,cy,r,density in disks:
        center=cx*np.cos(angles)+cy*np.sin(angles)
        distance=offset[:,None]-center[None,:]
        sinogram+=2*density*np.sqrt(np.maximum(r*r-distance*distance,0))
    a.imshow(image,origin="lower",extent=(-1,1,-1,1),cmap="gray",vmin=0,vmax=1);a.grid(False)
    a.set(xlabel="x",ylabel="y",title="Three overlapping disks",xticks=[-1,0,1],yticks=[-1,0,1])
    b.imshow(sinogram,origin="lower",extent=(0,180,-1,1),aspect="auto",cmap="viridis");b.grid(False)
    b.set(xlabel="Projection angle (deg)",ylabel="Detector offset",title="Analytic sinogram",xticks=[0,90,180])
    finish(fig,15,"Synthetic parallel-beam geometry")
    return note("CTの投影", "3枚の円板の密度を重ねた128²phantom。各円板の線積分2ρ√(r²−d²)を120角度×128検出位置で解析計算。", "断面像とそれが生むsinogramを対にして順問題を示す。", "再構成実験ではない。実CTの線量・散乱・多色性・検出器応答は含まない。")


def p16():
    fig,axes=canvas("MRI: incomplete Fourier sampling and zero filling",3)
    _,image,_=phantom();k=np.fft.fftshift(np.fft.fft2(image));mask=np.zeros_like(image)
    mask[::4,:]=1;mask[60:68,:]=1;recon=np.abs(np.fft.ifft2(np.fft.ifftshift(k*mask)))
    for ax,data,title in zip(axes,[image,mask,recon],["Object", "k-space mask", "Zero-filled magnitude"]):
        ax.imshow(data,origin="lower",cmap="gray",vmin=0,vmax=1);ax.set_title(title,fontsize=12);ax.set_xticks([]);ax.set_yticks([]);ax.grid(False)
    finish(fig,16,"Synthetic FFT example; no learned reconstruction")
    return note("MRIのFourier標本化", "128²の合成像を2D FFTし、4行おきと中心8行を保持。未観測成分を0として逆FFTした絶対値を表示。", "同じ元像でも標本化の欠落で零埋め像が変形する。", "単一コイル・理想Cartesian・無雑音の例。MRIの臨床品質や高度な再構成の性能を示さない。",sampling_fraction=float(mask.mean()))


def p17():
    fig,(a,b)=canvas("Blur inversion requires control of weak frequencies",2)
    n=256;x=np.linspace(0,1,n,endpoint=False);truth=np.exp(-((x-.3)/.035)**2)+.7*((x>.58)&(x<.73))
    d=np.minimum(np.arange(n),n-np.arange(n));kernel=np.exp(-.5*(d/4)**2);kernel/=kernel.sum();H=np.fft.fft(kernel)
    rng=np.random.default_rng(1700);observed=np.fft.ifft(H*np.fft.fft(truth)).real+rng.normal(0,.015,n)
    regularization=.01;restored=np.fft.ifft(np.conj(H)*np.fft.fft(observed)/(abs(H)**2+regularization)).real
    a.plot(x,truth,"--",color=GRAY,label="Original");a.plot(x,observed,color=ORANGE,label="Blurred + noise")
    b.plot(x,truth,"--",color=GRAY,label="Original");b.plot(x,restored,color=TEAL,label="Regularized inverse")
    for ax,title in [(a,"Measurement"),(b,"Reconstruction")]:ax.set(xlabel="Position",ylabel="Amplitude",title=title,ylim=(-.2,1.2));ax.legend(frameon=False,fontsize=12)
    finish(fig,17)
    return note("ぼけと逆畳み込み", "256点の峰＋矩形信号を幅4pixelの周期Gaussianで畳み込み、seed1700雑音σ=.015。Fourier領域conj(H)Y/(|H|²+.01)で逆畳み込み。", "正則化は弱い周波数成分の増幅を抑える一方で細部や段差を変える。", "1次元周期畳み込み・既知kernelの単例。未知ぼけや実画像の性能を示さない。")


def p18():
    fig,(a,b,c)=canvas("MEG: an illustrative source-to-sensor map",3)
    angles=np.linspace(0,2*np.pi,6,endpoint=False);sources=np.linspace(0,2*np.pi,12,endpoint=False)
    L=np.cos(angles[:,None]-sources[None,:])/(1.2-.5*np.cos(angles[:,None]-sources[None,:]))**1.5
    L/=np.linalg.norm(L,axis=0,keepdims=True);x=np.zeros(12);x[[3,8]]=[1,-.7];y=L@x
    a.add_patch(Circle((0,0),.7,fill=False,edgecolor=GRAY,lw=1.7));a.scatter(np.cos(angles),np.sin(angles),c=TEAL,s=25)
    for j in [3,8]:a.arrow(.35*np.cos(sources[j]),.35*np.sin(sources[j]),.15,.17,width=.025,color=ORANGE,length_includes_head=True)
    a.set(xlim=(-1.15,1.15),ylim=(-1.15,1.15),aspect="equal",title="Sensor / source sketch");a.axis("off")
    b.imshow(L,aspect="auto",cmap="RdBu_r",vmin=-1,vmax=1);b.grid(False);b.set(xlabel="Source index",ylabel="Sensor",title=r"Toy matrix $L$");b.set_xticks([0,5,11],[1,6,12]);b.set_yticks([0,5],[1,6])
    c.stem(np.arange(1,7),y,linefmt=TEAL,markerfmt="o",basefmt=GRAY);c.set(xlabel="Sensor",ylabel="Amplitude",title=r"$y=Lx$",xticks=[1,3,6])
    finish(fig,18,"Illustrative matrix, not a physical head model")
    return note("MEGの線形観測モデル", "円上6センサと12候補sourceの角度差からcos/(1.2−.5cos)^1.5を生成し列正規化した玩具行列。2つの係数からy=Lxを計算。", "source、lead-fieldに相当する行列、観測チャンネルの関係を示す。", "このLはMaxwell方程式や実頭部形状から求めたMEG lead fieldではない。局在精度・臨床性能・実MEG再現性の主張は一切ない。")


def p19():
    fig,(ax,)=canvas("Overlapping peaks make decomposition model-dependent")
    x=np.linspace(80,120,500);peaks=[.7*np.exp(-.5*((x-95)/1.2)**2),np.exp(-.5*((x-98)/1.8)**2),.45*np.exp(-.5*((x-106)/1.1)**2)]
    total=sum(peaks);rng=np.random.default_rng(1900);observed=total+rng.normal(0,.015,len(x))
    ax.plot(x,observed,color=INK,lw=1.8,label="Observed mixture")
    for i,(peak,color) in enumerate(zip(peaks,[TEAL,ORANGE,BLUE]),1):ax.plot(x,peak,"--",color=color,label=f"Component {i}")
    ax.set(xlabel="Spectral coordinate (arbitrary units)",ylabel="Intensity",xlim=(88,113),ylim=(-.1,1.4))
    ax.legend(frameon=False,loc="upper right",ncol=2,fontsize=12)
    finish(fig,19,"Synthetic Gaussian peaks")
    return note("スペクトル混合", "中心95,98,106、標準偏差1.2,1.8,1.1、振幅.7,1,.45のGaussianを重ね、seed1900雑音σ=.015を加えた。", "近接成分が合成される様子と、構成成分を知った場合の内訳を示す。", "成分を推定するアルゴリズムを実行した図ではなく、化合物同定や質量分析の精度検証ではない。")


def p20():
    fig,(ax,)=canvas("Seismic travel times depend on paths and wave speeds")
    ax.add_patch(Rectangle((0,0),8,2,color="#edf3f4",zorder=0));ax.add_patch(Rectangle((0,2),8,2,color="#f7eee5",zorder=0))
    ax.axhline(2,color=GRAY,lw=1);source=np.array([.8,3.4]);times=[]
    for receiver,color in zip([2.8,4.8,6.8],[TEAL,ORANGE,BLUE]):
        crossing=np.linspace(.8,receiver,4001);t=np.sqrt((crossing-.8)**2+1.4**2)/3.5+np.sqrt((receiver-crossing)**2+2**2)/2
        j=np.argmin(t);times.append(float(t[j]));ax.plot([.8,crossing[j],receiver],[3.4,2,0],color=color,lw=2)
        ax.scatter([receiver],[0],marker="v",color=color,s=55,zorder=4);ax.text(receiver,.26,f"{t[j]:.2f} s",ha="center",fontsize=12)
    ax.scatter(*source,marker="*",s=130,color=INK,zorder=5)
    ax.text(.3,.65,"2.0 km/s",fontsize=12);ax.text(6,3.55,"3.5 km/s",fontsize=12)
    ax.set(xlim=(0,8),ylim=(4,-.25),xlabel="Horizontal distance (km)",ylabel="Depth (km)")
    finish(fig,20,"Ideal two-layer, isotropic ray model")
    return note("地震波走時", "2層の速度を上2.0km/s、下3.5km/sに設定。震源(.8,3.4km)から地表3受信点への界面交点を4001点探索し走時を最小化。", "走時は経路と速度に依存し、屈折した最短時間経路を与える。", "2次元・均質等方2層・幾何光学近似。弾性波全波動、散乱、異方性、推定誤差は扱わない。",travel_times_seconds=times)


def p21():
    fig,(ax,)=canvas("Spectral bands sample only part of a reflectance curve")
    wavelength=np.linspace(400,1000,500)
    vegetation=.06+.45/(1+np.exp(-(wavelength-720)/15))+.05*np.exp(-.5*((wavelength-550)/30)**2)-.03*np.exp(-.5*((wavelength-670)/22)**2)
    water=.07*np.exp(-(wavelength-400)/200)+.01;soil=.12+.0003*(wavelength-400)
    for lo,hi,label,color in [(450,490,"B",BLUE),(530,570,"G",TEAL),(650,680,"R",ORANGE),(800,900,"NIR",GRAY)]:
        ax.axvspan(lo,hi,color=color,alpha=.11);ax.text((lo+hi)/2,.57,label,ha="center",fontsize=12,color=color)
    ax.plot(wavelength,vegetation,color=TEAL,label="Vegetation-like");ax.plot(wavelength,soil,color=ORANGE,label="Soil-like");ax.plot(wavelength,water,color=BLUE,label="Water-like")
    ax.set(xlabel="Wavelength (nm)",ylabel="Reflectance",xlim=(400,1000),ylim=(0,.63))
    ax.legend(frameon=False,fontsize=12,loc="center left")
    finish(fig,21,"Illustrative curves, not measured spectra")
    return note("リモートセンシングの分光帯域", "sigmoid、Gaussian、直線、指数減衰を組み合わせた仮想反射率曲線。B450–490、G530–570、R650–680、NIR800–900nmを帯域例として重ねる。", "連続スペクトルの一部だけを有限帯域で観測する関係を可視化。", "実測物質スペクトルや特定衛星の帯域応答ではない。物質分類性能は示していない。")


def p22():
    fig,(ax,)=canvas("Gradient-descent residuals from an explicit linear problem")
    rng=np.random.default_rng(2200);U,_=np.linalg.qr(rng.normal(size=(24,10)));V,_=np.linalg.qr(rng.normal(size=(10,10)))
    A=U@np.diag(np.geomspace(1,20,10))@V.T;xtrue=rng.normal(size=10);y=A@xtrue;L=np.linalg.norm(A,2)**2
    finals={}
    for ratio,color in [(.4,ORANGE),(1.8,TEAL)]:
        x=np.zeros(10);residual=[]
        for _ in range(101):residual.append(np.linalg.norm(A@x-y)/np.linalg.norm(y));x-=(ratio/L)*(A.T@(A@x-y))
        ax.semilogy(np.arange(101),residual,color=color,label=f"Step = {ratio:g} / L");finals[str(ratio)]=float(residual[-1])
    ax.set(xlabel="Iteration",ylabel="Relative residual",xlim=(0,100));ax.legend(frameon=False)
    finish(fig,22,"Actual gradient descent; fixed seed 2200")
    return note("反復法の残差", "seed2200で24×10行列を直交因子と特異値geomspace(1,20,10)から作成。無雑音y=Axtrueに対し初期0、勾配降下のstep=.4/Lと1.8/Lを100反復比較。", "同じ目的関数でもステップ幅で有限反復の残差が変わる。", "2つの安全なステップ幅の一例。全アルゴリズムの比較、一般の収束速度保証や実測評価ではない。",final_relative_residual=finals)


def p23():
    fig,(ax,)=canvas("Learned unrolling alternates data and learned updates",diagram=True)
    ax.set(xlim=(0,1),ylim=(0,1));ax.text(.025,.58,r"$x_0$",ha="center",va="center",fontsize=17)
    for i,x in enumerate([.09,.38,.67],1):
        box(ax,x,.35,.21,.45,f"Stage {i}\nData step\nLearned update",[TEAL,BLUE,ORANGE][i-1])
        if i<3:arrow(ax,(x+.22,.58),(x+.28,.58))
    arrow(ax,(.045,.58),(.08,.58));arrow(ax,(.89,.58),(.95,.58));ax.text(.975,.58,r"$x_K$",ha="center",va="center",fontsize=17)
    ax.text(.49,.16,r"Training adjusts parameters $\theta_1,\ldots,\theta_K$",ha="center",fontsize=13)
    finish(fig,23,"Architecture schematic, not a trained model")
    return note("展開型ネットワーク", "3段のデータ整合ステップと学習更新を自作した構成図。", "反復計算の構造を有限段数の学習可能な写像に取り込む考え方。", "学習や性能実験は行っていない。データ整合、安定性、一般化が自動的に保証される図ではない。")


def p24():
    fig,(ax,)=canvas("A fixed model under an input-range shift")
    rng=np.random.default_rng(2400);train_x=rng.uniform(-1,1,80);train_y=np.sin(2*train_x)+rng.normal(0,.08,80)
    coefficients=np.polyfit(train_x,train_y,3);records={}
    for label,key,low,high,color in [("Same input range [-1, 1]","same_range",-1,1,TEAL),("Shifted range [1.2, 2.2]","shifted_range",1.2,2.2,ORANGE)]:
        x=rng.uniform(low,high,300);y=np.sin(2*x)+rng.normal(0,.08,300);error=np.polyval(coefficients,x)-y
        absolute=np.sort(abs(error));ax.step(absolute,np.arange(1,len(x)+1)/len(x),where="post",color=color,label=label)
        records[key]={"rmse":float(np.sqrt(np.mean(error**2))),"median_absolute_error":float(np.median(abs(error))),"n":len(x)}
    ax.set(xlabel="Absolute prediction error",ylabel="Cumulative fraction",ylim=(0,1.03),xlim=(0,None))
    ax.legend(frameon=False,loc="lower right",fontsize=12)
    finish(fig,24,"Synthetic cubic fit; identical model and noise level")
    return note("分布変化の単一モデル例", "seed2400、80学習点x~U[-1,1]、y=sin(2x)+N(0,.08²)に3次多項式を最小二乗適合。係数を固定し、同範囲とU[1.2,2.2]の各300試験点を同じ真の関数・雑音で生成。絶対予測誤差の経験累積分布を描画。", "左にある誤差分布ほど誤差が小さい。入力域が変わる外挿で、このモデルの誤差分布が変化した実計算。", "一般の分布シフトで必ず誤差が増すという定理ではない。実データ・学習済みAIの性能比較ではない。",seed=2400,training_size=80,noise_sd=.08,polynomial_coefficients=coefficients.tolist(),test_metrics=records)


def p25():
    fig,(a,b)=canvas("The same RMSE can hide different error structures",2)
    n=64;x=np.linspace(0,1,n);truth=np.where(x<.5,.2,1.);spike=np.zeros(n);spike[19]=.8;oscillation=.1*(-1.)**np.arange(n)
    metrics=[]
    for ax,error,color,title in [(a,spike,ORANGE,"One localized artifact"),(b,oscillation,TEAL,"Distributed oscillation")]:
        estimate=truth+error;rmse=np.sqrt(np.mean(error**2));metrics.append(float(rmse))
        ax.plot(x,truth,"--",color=GRAY,lw=1.5,label="Reference");ax.plot(x,estimate,color=color,label="Estimate")
        ax.set(xlabel="Position",ylabel="Amplitude",ylim=(-.05,1.35),title=title)
        ax.text(.03,1.18,f"RMSE = {rmse:.2f}",fontsize=12);ax.legend(loc="lower right",frameon=False,fontsize=12)
    finish(fig,25,"Exactly matched RMSE: 0.10")
    return note("同じRMSEと異なる誤差構造", "64点の段差信号に、1点だけ.8の誤差と全点に±.1の交互誤差を付加。両者のRMSEは厳密に.1。", "スカラー指標だけでは誤差の局在や形状の違いを表せない。", "どちらを良いと評価するかは用途次第で、本図は一方の品質を一般的に優越と判定しない。",rmse=metrics)


def p26():
    fig,axes=canvas("A small input perturbation on a common intensity scale",3)
    _,image,_=phantom();row,col=np.indices(image.shape);perturb=.04*np.sin(2*np.pi*col/11)*np.sin(2*np.pi*row/13);changed=image+perturb
    for ax,data,title in zip(axes[:2],[image,changed],["Reference input","Perturbed input"]):
        ax.imshow(data,cmap="gray",origin="lower",vmin=0,vmax=1);ax.set_title(title,fontsize=12);ax.axis("off")
    axes[2].imshow(perturb,cmap="RdBu_r",origin="lower",vmin=-.04,vmax=.04);axes[2].set_title("Difference: -0.04 to 0.04",fontsize=12);axes[2].axis("off")
    finish(fig,26,"Synthetic input perturbation; no output robustness claim")
    return note("摂動の可視化", "128²phantomに振幅.04の2次元sin積を加算。入力2枚は共通のgray[0,1]、差分はRdBu[-.04,.04]で表示。", "見た目の比較は共通スケールと差分表示を併用する。", "演算データはクリップしていないが入力の表示では[0,1]外が飽和する。再構成器を通しておらず頑健性や敵対的攻撃成功率は評価していない。",perturbation_linf=float(np.max(abs(perturb))),perturbation_l2=float(np.linalg.norm(perturb)))


def p27():
    fig,(ax,)=canvas("A reproducible result includes its generation and checks",diagram=True)
    ax.set(xlim=(0,1),ylim=(0,1));labels=["Inputs","Config + seed","Computation","Checks","Artifacts"]
    for i,label in enumerate(labels):
        x=.03+i*.195;box(ax,x,.47,.155,.27,label,[TEAL,BLUE,TEAL,ORANGE,BLUE][i],fontsize=12)
        if i<4:arrow(ax,(x+.17,.605),(x+.183,.605))
    details=["Data origin","Parameters","Environment","Errors + units","Figure + notes"]
    for i,text in enumerate(details):ax.text(.1075+i*.195,.31,text,ha="center",fontsize=12,color=GRAY)
    ax.text(.5,.11,"A plotted curve should be traceable to executable steps.",ha="center",fontsize=12)
    finish(fig,27,"Conceptual reproducibility workflow")
    return note("再現可能性", "入力・設定とseed・計算環境・検証・成果物を結ぶ自作工程図。", "図の曲線を生成したコード、入力、仮定、検証まで辿れる構成を示す。", "保存するだけで独立再現や実験の妥当性が証明されるわけではない。アプリのバージョン管理機能を提案する図ではない。")


def p28():
    fig,(ax,)=canvas("Method ingredients: a taxonomy, not a performance ranking")
    matrix=np.array([[1,1,0,0],[1,1,0,0],[1,1,1,0],[1,1,0,1]])
    ax.imshow(matrix,cmap=ListedColormap(["#eef2f4",TEAL]),vmin=0,vmax=1,aspect="auto")
    ax.grid(False)
    ax.set_xticks(np.arange(4),["Forward map","Penalty / prior","Posterior model","Training data"])
    ax.set_yticks(np.arange(4),["Tikhonov","L1 penalty","Gaussian Bayes","Unrolled model"])
    ax.tick_params(axis="both",length=0)
    for i in range(4):
        for j in range(4):ax.text(j,i,"explicit" if matrix[i,j] else "not used",ha="center",va="center",color="white" if matrix[i,j] else GRAY,fontsize=12)
    fig.subplots_adjust(left=.23,bottom=.24,right=.985,top=.79)
    finish(fig,28,"Selected formulations only; no numerical scores")
    return note("方法の整理", "4つの代表的な定式化で順写像、罰則/事前、事後分布モデル、学習データを明示的に使うかを二値で整理した概念表。", "色は性能点数ではなく、図示した定式化における構成要素の有無。", "L1行は罰則最適化として表し、MAP推定とは区別した。各方法族の全変種を網羅しない。not usedはその要素を組み合わせられないことを意味しない。Unrolled modelのpriorは学習された更新の意味である。")


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pages",nargs="+",type=int,default=list(range(3,29)))
    args=parser.parse_args();OUT.mkdir(parents=True,exist_ok=True)
    notes_path=ROOT/"notes.json"
    notes=json.loads(notes_path.read_text()) if notes_path.exists() else {}
    for page in args.pages:
        if not 3<=page<=28:parser.error("pages must be 3..28")
        notes[f"p{page:02d}"]=globals()[f"p{page:02d}"]()
        notes[f"p{page:02d}"].update(image=f"images/p{page:02d}.png",dimensions_pixels=[1760,792],original_artwork=True)
        print(f"Generated p{page:02d}",flush=True)
    notes_path.write_text(json.dumps(notes,ensure_ascii=False,indent=2)+"\n")


if __name__=="__main__":main()
